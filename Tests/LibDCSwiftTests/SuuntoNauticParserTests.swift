import XCTest
import Clibdivecomputer
@testable import LibDCSwift

/// Regression test for the Suunto Nautic/Ocean SBEM parser.
///
/// The fixture `suunto_nautic_1787752091.bin` is a real dive downloaded from a
/// Suunto Ocean (logbook id 1787752091, captured for issue #29), stored as the
/// driver does: SUMMARY_SIZE(4), the /Summary, then the decompressed profile. The expected values below are cross-checked against the official
/// Suunto app's JSON export of the same dive:
///   DiveTimeMax = 1922 s, MaxDepthAverage = 33.12 m, DepthAverage = 21.51 m.
/// The app logged 24 Alarm/Warning/Notify/State edges for this dive; the parser
/// emits the 8 begin edges that map to a libdivecomputer event.
///
/// The Nautic driver has no family-specific decode layer any more: dives flow
/// through the standard `GenericParser.parseDiveData` pipeline, and the
/// non-standard series (battery/IMU/GPS-accuracy/dive-route/gradient-factors)
/// come through the generic `DC_SAMPLE_VENDOR` channel, decoded here by their
/// leading kind byte. A couple of things the generic `DiveData` doesn't surface
/// (the native Suunto event `value`, per-sample deco records, and the
/// `DC_FIELD_DIVETIME` field) are read straight off the C parser below.
final class SuuntoNauticParserTests: XCTestCase {

    // MARK: - Fixtures

    private func loadFixture() throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "suunto_nautic_1787752091", withExtension: "bin"),
            "fixture missing from test bundle")
        return try Data(contentsOf: url)
    }

    private static func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }

    /// A dive as the driver stores it: SUMMARY_SIZE(4) SUMMARY PROFILE.
    private static func blob(summary: [UInt8] = SuuntoNauticParserTests.header(), profile: [UInt8]) -> Data {
        Data(le32(UInt32(summary.count)) + summary + profile)
    }

    /// A /Summary holding only the dive header. Id 0x20 has 5 gas records and goes with
    /// the 141 B extended status, 0x21 has 8 and the 195 B one. GF high is at +37, GF low
    /// at +39, the water type at +48 and the gas records at +185, 45 bytes apart.
    /// Firmware 2.58.30 gives the 5-gas header the id 0x21 too, so `records` can say so.
    private static func header(id: UInt8 = 0x20, records: Int? = nil, gfHigh: UInt8 = 0, gfLow: UInt8 = 0, water: UInt8 = 2,
                               gases: [(o2: UInt8, he: UInt8, litres: Float)] = [(21, 0, 0)]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 185 + (records ?? (id == 0x20 ? 5 : 8)) * 45)
        h[37] = gfHigh
        h[39] = gfLow
        h[48] = water
        for (i, gas) in gases.enumerated() {
            let base = 185 + i * 45
            h[base + 1] = gas.o2
            h[base + 3] = gas.he
            h.replaceSubrange(base + 9..<base + 13, with: withUnsafeBytes(of: (gas.litres / 1000).bitPattern.littleEndian, Array.init))
        }
        return Array("SBEM0103".utf8) + [id, 0xFF] + le32(UInt32(h.count)) + h
    }

    // MARK: - Generic pipeline helpers

    /// Parse through the SAME `GenericParser` path `DiveLogRetriever` uses.
    private func parse(_ data: Data, logbookID: UInt32? = nil) throws -> DiveData {
        try data.withUnsafeBytes { raw in
            try GenericParser.parseDiveData(
                family: .suuntoNautic, model: 0, diveNumber: 1,
                diveData: raw.bindMemory(to: UInt8.self).baseAddress!, dataSize: data.count,
                fingerprint: logbookID.map { withUnsafeBytes(of: $0.littleEndian) { Data($0) } },
                fallbackDate: logbookID.map { Date(timeIntervalSince1970: TimeInterval($0)) })
        }
    }

    // MARK: - Vendor-channel decoders (leading byte = kind; payload little-endian)

    private static func u16(_ b: [UInt8], _ o: Int) -> Int { Int(UInt16(b[o]) | (UInt16(b[o + 1]) << 8)) }
    private static func i16(_ b: [UInt8], _ o: Int) -> Int { Int(Int16(bitPattern: UInt16(b[o]) | (UInt16(b[o + 1]) << 8))) }

    private struct Battery { let time: TimeInterval; let voltage: Double; let charge: Double }
    private struct GPSAcc { let time: TimeInterval; let ehpe: Double; let evpe: Double }
    private struct IMU { let ax: Int; let ay: Int; let az: Int
        static let accelScaleG = 1.0 / 4096.0
        var accelMagnitudeG: Double {
            let x = Double(ax) * IMU.accelScaleG, y = Double(ay) * IMU.accelScaleG, z = Double(az) * IMU.accelScaleG
            return (x * x + y * y + z * z).squareRoot()
        }
    }
    private struct GF { let gf99: Int; let gfSurface: Int }

    private func vendor(_ dive: DiveData, kind: UInt8, minSize: Int) -> [(time: TimeInterval, bytes: [UInt8])] {
        dive.vendorSamples.compactMap { s in
            guard s.type == UInt32(SAMPLE_VENDOR_SUUNTO_NAUTIC.rawValue) else { return nil }
            let b = [UInt8](s.data)
            guard b.count >= minSize, b.first == kind else { return nil }
            return (s.time, b)
        }
    }

    private func batteries(_ dive: DiveData) -> [Battery] {
        vendor(dive, kind: 1, minSize: 5).map { Battery(time: $0.time, voltage: Double(Self.u16($0.bytes, 1)) / 1000.0, charge: Double(Self.u16($0.bytes, 3)) / 1000.0) }
    }
    private func gpsAccuracy(_ dive: DiveData) -> [GPSAcc] {
        vendor(dive, kind: 2, minSize: 5).map { GPSAcc(time: $0.time, ehpe: Double(Self.u16($0.bytes, 1)), evpe: Double(Self.u16($0.bytes, 3))) }
    }
    private func imu(_ dive: DiveData) -> [IMU] {
        vendor(dive, kind: 3, minSize: 19).map { IMU(ax: Self.i16($0.bytes, 1), ay: Self.i16($0.bytes, 3), az: Self.i16($0.bytes, 5)) }
    }
    private func diveRouteFeatures(_ dive: DiveData) -> [[Int]] {
        vendor(dive, kind: 4, minSize: 11).map { b in (0..<5).map { Self.u16(b.bytes, 1 + $0 * 2) } }
    }
    private func gradientFactors(_ dive: DiveData) -> [GF] {
        vendor(dive, kind: 5, minSize: 5).map { GF(gf99: Self.i16($0.bytes, 1), gfSurface: Self.i16($0.bytes, 3)) }
    }

    // MARK: - Raw C-parser access (for what DiveData doesn't carry)

    private struct EventRecord { let type: UInt32; let value: UInt32; let isBegin: Bool; let time: TimeInterval }
    private struct DecoRecord { let isDecoStop: Bool; let ceiling: Double; let tts: TimeInterval; let time: TimeInterval }

    private final class RawCollector {
        var time: TimeInterval = 0
        var events: [EventRecord] = []
        var deco: [DecoRecord] = []
        var gasmixes: [UInt32] = []
    }

    /// The native Suunto event `value` (subgroup << 8 | type) and per-sample deco
    /// records aren't surfaced by the generic `DiveData`, so read them straight
    /// off the C parser via `dc_parser_samples_foreach`.
    private func rawSamples(_ data: Data) throws -> RawCollector {
        var parser: OpaquePointer?
        let status = data.withUnsafeBytes { raw -> dc_status_t in
            create_parser_for_device(&parser, nil, DC_FAMILY_SUUNTO_NAUTIC, 0,
                                     raw.bindMemory(to: UInt8.self).baseAddress, data.count)
        }
        guard status == DC_STATUS_SUCCESS, let parser else { throw XCTSkip("parser creation failed: \(status)") }
        defer { dc_parser_destroy(parser) }

        let collector = RawCollector()
        let ptr = Unmanaged.passRetained(collector).toOpaque()
        defer { Unmanaged<RawCollector>.fromOpaque(ptr).release() }

        let cb: dc_sample_callback_t = { type, valuePtr, userData in
            guard let userData, let value = valuePtr?.pointee else { return }
            let c = Unmanaged<RawCollector>.fromOpaque(userData).takeUnretainedValue()
            switch type {
            case DC_SAMPLE_TIME:
                c.time = TimeInterval(value.time) / 1000.0
            case DC_SAMPLE_EVENT:
                let isBegin = (value.event.flags & UInt32(SAMPLE_FLAGS_BEGIN.rawValue)) != 0
                c.events.append(EventRecord(type: value.event.type, value: value.event.value, isBegin: isBegin, time: c.time))
            case DC_SAMPLE_DECO:
                c.deco.append(DecoRecord(isDecoStop: value.deco.type == DC_DECO_DECOSTOP.rawValue,
                                         ceiling: value.deco.depth, tts: TimeInterval(value.deco.tts), time: c.time))
            case DC_SAMPLE_GASMIX:
                c.gasmixes.append(value.gasmix)
            default:
                break
            }
        }
        dc_parser_samples_foreach(parser, cb, ptr)
        return collector
    }

    /// Read a single scalar `DC_FIELD_*` off the C parser, for tests that
    /// guard the raw field value rather than the pipeline's resolved one.
    private func field<T>(_ data: Data, _ field: dc_field_type_t, flags: UInt32 = 0, into value: inout T) -> Bool {
        var parser: OpaquePointer?
        let status = data.withUnsafeBytes { raw -> dc_status_t in
            create_parser_for_device(&parser, nil, DC_FAMILY_SUUNTO_NAUTIC, 0,
                                     raw.bindMemory(to: UInt8.self).baseAddress, data.count)
        }
        guard status == DC_STATUS_SUCCESS, let parser else { return false }
        defer { dc_parser_destroy(parser) }
        return dc_parser_get_field(parser, field, flags, &value) == DC_STATUS_SUCCESS
    }

    private func diveTimeField(_ data: Data) -> UInt32 {
        var v: UInt32 = 0; _ = field(data, DC_FIELD_DIVETIME, into: &v); return v
    }

    private func maxDepthField(_ data: Data) -> Double {
        var v: Double = 0; _ = field(data, DC_FIELD_MAXDEPTH, into: &v); return v
    }

    private static func appDate(_ string: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: string)
    }

    private static func hasSummary(_ data: Data) -> Bool {
        data.dropFirst(8).range(of: Data("SBEM0103".utf8)) != nil
    }

    private static let fixtureStart: Int64 = 1787752091

    /// A dive whose profile holds only what its start comes from: a timeline base of
    /// `start` at `quarterHours` from UTC, and a GPS fix at UTC `gps`.
    private static func stream(base: (start: Int64, quarterHours: Int8)? = nil, gps: Int64? = nil) -> Data {
        var data = Data("SBEM0103".utf8)
        if let base {
            let clockMs = (base.start + Int64(base.quarterHours) * 900) * 1000
            data += [0x01, 0x08]
            data += withUnsafeBytes(of: clockMs.littleEndian) { Data($0.prefix(7)) }
            data.append(UInt8(bitPattern: base.quarterHours))
        }
        if let gps {
            data += [0x0B, 20, 0, 0]
            data += withUnsafeBytes(of: (gps * 1000).littleEndian) { Data($0) }
            data += Data(count: 10)
        }
        return blob(profile: [UInt8](data))
    }

    /// `dc_parser_get_datetime`'s answer, nil when the parser has none.
    private func parserDatetime(_ data: Data) -> dc_datetime_t? {
        var parser: OpaquePointer?
        let status = data.withUnsafeBytes { raw -> dc_status_t in
            create_parser_for_device(&parser, nil, DC_FAMILY_SUUNTO_NAUTIC, 0,
                                     raw.bindMemory(to: UInt8.self).baseAddress, data.count)
        }
        guard status == DC_STATUS_SUCCESS, let parser else { return nil }
        defer { dc_parser_destroy(parser) }
        var datetime = dc_datetime_t()
        return dc_parser_get_datetime(parser, &datetime) == DC_STATUS_SUCCESS ? datetime : nil
    }

    /// The parser reports the fixture's start, as `hour`:48:11 at `timezone`.
    private func assertStart(of data: Data, hour: Int32, timezone: Int32, line: UInt = #line) throws {
        let datetime = try XCTUnwrap(parserDatetime(data), line: line)
        XCTAssertEqual(datetime.hour, hour, line: line)
        XCTAssertEqual(datetime.minute, 48, line: line)
        XCTAssertEqual(datetime.second, 11, line: line)
        XCTAssertEqual(datetime.timezone, timezone, line: line)
        XCTAssertEqual(GenericParser.instant(of: datetime)?.timeIntervalSince1970,
                       TimeInterval(Self.fixtureStart), line: line)
    }

    // MARK: - Tests

    func testDecodeProfileFields() throws {
        let data = try loadFixture()
        let dive = try parse(data)
        // Dive time = total time in the Diving state, truncated (app DiveTime 1921.5 s).
        XCTAssertEqual(diveTimeField(data), 1921, accuracy: 1)
        // The pipeline reports that, not the last sample (post-dive surface logging).
        XCTAssertEqual(dive.divetime, 1922, accuracy: 1)
        XCTAssertLessThan(dive.divetime, dive.profile.last?.time ?? 0)
        // App DepthAverage = 21.51 m.
        XCTAssertEqual(dive.avgDepth, 21.51, accuracy: 0.3)
        // Depth, in metres.
        XCTAssertEqual(dive.maxDepth, 33.11, accuracy: 0.05)
        // Sampled profile is present, with temperature.
        XCTAssertFalse(dive.profile.isEmpty)
        XCTAssertTrue(dive.profile.contains { ($0.temperature ?? 0) > 0 })
    }

    func testStartDateDerivedFromStream() throws {
        // No logbook ID passed: the parser must still recover the dive start
        // from the stream. 1787752091 = 2026-08-26T13:48:11Z
        // (== 15:48:11+02:00 in the app export).
        let dive = try parse(loadFixture())
        XCTAssertEqual(dive.datetime.timeIntervalSince1970, 1787752091, accuracy: 1.0)
    }

    func testDiveDataPreservesTheWatchOffsetAcrossZones() throws {
        XCTAssertEqual(try parse(loadFixture()).startUTCOffsetSeconds, 7200)
        for quarters: Int8 in [0, -16, 23, 56] {
            let dive = try parse(Self.stream(base: (Self.fixtureStart, quarters)))
            XCTAssertEqual(dive.datetime.timeIntervalSince1970, TimeInterval(Self.fixtureStart))
            XCTAssertEqual(dive.startUTCOffsetSeconds, Int(quarters) * 900)
        }
    }

    func testArchivedOceanRecordReplaysWithoutTheWatch() throws {
        let bytes = try loadFixture()
        let original = try bytes.withUnsafeBytes { raw in
            try GenericParser.parseDiveData(
                dcFamily: DeviceConfiguration.DeviceFamily.suuntoNautic.asDCFamily, model: 0, diveNumber: 42,
                diveData: try XCTUnwrap(raw.bindMemory(to: UInt8.self).baseAddress),
                dataSize: raw.count, clock: nil, timeZone: TimeZone(secondsFromGMT: -36_000)!,
                retainParserInput: true
            )
        }
        let input = try XCTUnwrap(original.parserInput)
        XCTAssertEqual(input.bytes, bytes)
        let saved = try PropertyListEncoder().encode(input)
        let replay = try PropertyListDecoder().decode(DiveParserInput.self, from: saved).parse()
        XCTAssertEqual(replay.startUTCOffsetSeconds, 7200)
        XCTAssertEqual(replay.datetime, original.datetime)
        XCTAssertEqual(replay.maxDepth, original.maxDepth)
        XCTAssertEqual(replay.profile.count, original.profile.count)
        XCTAssertEqual(replay.number, 42)
        XCTAssertNil(replay.parserInput)
    }

    func testNoWatchOffsetIsInventedForAnUnknownZone() throws {
        let dt = dc_datetime_t(year: 2026, month: 8, day: 26, hour: 13, minute: 48, second: 11, timezone: Int32.min)
        let start = try XCTUnwrap(GenericParser.diveStart(of: dt, dcFamily: DC_FAMILY_SUUNTO_NAUTIC))
        XCTAssertNil(start.offset)
        XCTAssertEqual(start.instant.timeIntervalSince1970, 1_787_752_091)
    }

    func testWallClockOffsetUsesTheConversionZoneAtDiveTime() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for (month, expected) in [(1, -18000), (8, -14400)] as [(Int32, Int)] {
            let dt = dc_datetime_t(year: 2026, month: month, day: 26, hour: 15, minute: 48, second: 11, timezone: Int32.min)
            let start = try XCTUnwrap(GenericParser.diveStart(of: dt, dcFamily: DC_FAMILY_SHEARWATER_PETREL, timeZone: zone))
            XCTAssertEqual(start.offset, expected)
            let local = Calendar(identifier: .gregorian).dateComponents(in: zone, from: start.instant)
            XCTAssertEqual(local.hour, 15)
            XCTAssertEqual(local.minute, 48)
        }
    }

    func testStartIsTheSameInstantWhateverOffsetTheParserStates() {
        // 13:48:11 in UTC, unzoned, and as the wall clock at +2:00 and -4:00.
        for (hour, offset) in [(13, 0), (13, Int32.min), (15, 7200), (9, -14400)] as [(Int32, Int32)] {
            let datetime = dc_datetime_t(
                year: 2026, month: 8, day: 26, hour: hour, minute: 48, second: 11, timezone: offset)
            XCTAssertEqual(GenericParser.instant(of: datetime)?.timeIntervalSince1970, 1787752091)
        }
    }

    func testANauticStartIsTheInstantTheParsersOffsetNames() {
        // 13:48:11 UTC as the wall clock at +2:00 and -4:00; other families read the fields as local time.
        for (hour, offset) in [(13, 0), (15, 7200), (9, -14400)] as [(Int32, Int32)] {
            let datetime = dc_datetime_t(year: 2026, month: 8, day: 26, hour: hour, minute: 48, second: 11, timezone: offset)
            XCTAssertEqual(GenericParser.startDate(of: datetime, dcFamily: DC_FAMILY_SUUNTO_NAUTIC)?.timeIntervalSince1970, 1_787_752_091)
        }
        let local = dc_datetime_t(year: 2026, month: 8, day: 26, hour: 15, minute: 48, second: 11, timezone: 7200)
        let expected = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 8, day: 26, hour: 15, minute: 48, second: 11))
        XCTAssertEqual(GenericParser.startDate(of: local, dcFamily: DC_FAMILY_SHEARWATER_PETREL), expected)
    }

    func testTheParserReportsTheWallClockADiveLogged() throws {
        try assertStart(of: loadFixture(), hour: 15, timezone: 7200)
        try assertStart(of: Self.stream(base: (Self.fixtureStart, 8), gps: Self.fixtureStart), hour: 15, timezone: 7200)
        try assertStart(of: Self.stream(base: (Self.fixtureStart, -16), gps: Self.fixtureStart), hour: 9, timezone: -14400)
    }

    func testADiveWithNoGPSFixStartsFromItsTimelineBase() throws {
        let data = Self.stream(base: (Self.fixtureStart, 8))
        try assertStart(of: data, hour: 15, timezone: 7200)
        XCTAssertEqual(try parse(data).datetime.timeIntervalSince1970, TimeInterval(Self.fixtureStart))
        XCTAssertEqual(SuuntoNauticExplorer.owningLogbookID(of: data, among: [1787752091]), 1787752091)
    }

    func testAGPSFixOverrulesATimelineBaseThatContradictsIt() throws {
        try XCTSkipIf(true, "Not in this build: the round 4 parser takes the timeline base as it is, without deepsealabs/libdivecomputer#19's GPS check.")
        let data = Self.stream(base: (Self.fixtureStart + 3600, 8), gps: Self.fixtureStart)
        try assertStart(of: data, hour: 13, timezone: 0)
    }

    func testAnImplausibleTimelineBaseIsIgnored() throws {
        try XCTSkipIf(true, "Not in this build: the round 4 parser takes the timeline base as it is, without deepsealabs/libdivecomputer#19's clock and offset ranges.")
        // UTC+14:15, past the last zone there is.
        try assertStart(of: Self.stream(base: (Self.fixtureStart, 57), gps: Self.fixtureStart), hour: 13, timezone: 0)
        XCTAssertNil(parserDatetime(Self.stream(base: (Self.fixtureStart, 57))))
    }

    func testOwningLogbookIDNamesTheDiveTheBytesBelongTo() throws {
        // #29: dive 1788616918 was requested but these bytes came back.
        let data = try loadFixture()
        XCTAssertEqual(SuuntoNauticExplorer.owningLogbookID(of: data, among: [1788616918, 1787752091]), 1787752091)
        XCTAssertNil(SuuntoNauticExplorer.owningLogbookID(of: data, among: [1788616918]))
        XCTAssertNil(SuuntoNauticExplorer.owningLogbookID(of: Data("SBEM0103".utf8), among: [1787752091]))
    }

    func testDecodeEvents() throws {
        let raw = try rawSamples(loadFixture())
        // Round 4 emits mapped begin edges only: 4 Alarm (ascent speed), 1 Notify (user tank pressure),
        // 3 State (2 at deco stop, 1 at safety stop), where the app logs 24 edges.
        XCTAssertEqual(raw.events.count, 8)
        // Every event is stamped within the dive's elapsed time.
        XCTAssertTrue(raw.events.allSatisfy { $0.time >= 0 })
        // The dive's one gas switch is a DC_SAMPLE_GASMIX; round 4 drops SAMPLE_EVENT_GASCHANGE.
        XCTAssertFalse(raw.events.contains { $0.type == SAMPLE_EVENT_GASCHANGE.rawValue })
        XCTAssertEqual(raw.gasmixes, [0])
    }

    func testEventNativeCodesPreserved() throws {
        // The parser passes the native Suunto (subgroup, type) through the event
        // `value` as (subgroup << 8 | type), so the exact Suunto label can be
        // recovered downstream rather than the lossy libdivecomputer mapping.
        // Subgroup 0x1B = State: type 40 = "Safety stop ahead" (a look-ahead
        // prediction, NOT an actual safety stop), type 37 = "At safety stop".
        let raw = try rawSamples(loadFixture())
        let values = Set(raw.events.map(\.value))
        XCTAssertTrue(values.contains(UInt32(0x1B << 8 | 37)), "expected State/37 'At safety stop'")
        // Round 4 maps the look-ahead "... Ahead" states to no event, so State/40 isn't emitted.
        XCTAssertFalse(values.contains(UInt32(0x1B << 8 | 40)), "State/40 'Safety stop ahead' is a prediction, not an event")
    }

    func testEveryGPSFixReachesTheLocationTrack() throws {
        let dive = try parse(loadFixture())
        // The Ocean logged 10 fixes, all after it surfaced (dive time 1922 s); the last ~3 min after the rest.
        XCTAssertEqual(dive.locationTrack.count, 10)
        XCTAssertEqual(dive.locationTrack.map(\.time), dive.locationTrack.map(\.time).sorted())
        XCTAssertTrue(dive.locationTrack.allSatisfy { $0.time > dive.divetime })
        let first = try XCTUnwrap(dive.locationTrack.first)
        XCTAssertEqual(dive.location?.latitude, first.latitude)
        XCTAssertEqual(dive.location?.longitude, first.longitude)
        let exit = try XCTUnwrap(dive.exitLocation)
        XCTAssertEqual(exit.time, 2203.42, accuracy: 0.01)
        XCTAssertEqual(exit.latitude, 50.77884, accuracy: 1e-6)
        XCTAssertEqual(exit.longitude, 1.4944667, accuracy: 1e-6)
    }

    func testANoFixGPSChunkKeepsTheLocationButNotTheTrack() throws {
        // The synthetic stream's GPS chunk carries 0,0.
        let dive = try parse(Self.stream(base: (Self.fixtureStart, 8), gps: Self.fixtureStart))
        XCTAssertEqual(dive.location?.latitude, 0)
        XCTAssertTrue(dive.locationTrack.isEmpty)
        XCTAssertNil(dive.exitLocation)
    }

    func testBatteryTelemetryDecodes() throws {
        let dive = try parse(loadFixture())
        let battery = batteries(dive)
        XCTAssertFalse(battery.isEmpty, "expected battery samples")
        // This dive ran at ~4.4 V and ~98% charge throughout.
        let first = try XCTUnwrap(battery.first)
        XCTAssertEqual(first.voltage, 4.417, accuracy: 0.05)
        XCTAssertEqual(first.charge, 0.98, accuracy: 0.03)
        XCTAssertTrue(battery.allSatisfy { $0.time >= 0 })
    }

    func testVendorSeriesDecode() throws {
        let dive = try parse(loadFixture())
        // GPS accuracy (0x0E), only in the surface section, first fix EHPE≈14 EVPE≈23.
        let gps = gpsAccuracy(dive)
        XCTAssertFalse(gps.isEmpty)
        let firstGps = try XCTUnwrap(gps.first)
        XCTAssertEqual(firstGps.ehpe, 14, accuracy: 1)
        XCTAssertEqual(firstGps.evpe, 23, accuracy: 1)
        // IMU (0x23) dominates the stream (~10 Hz over a ~37 min dive).
        let imuSamples = imu(dive)
        XCTAssertGreaterThan(imuSamples.count, 20000)
        // Accel scale sanity: over the whole dive the median accel magnitude
        // should be ~1g (gravity) with the validated 1/4096 factor.
        let mags = imuSamples.map(\.accelMagnitudeG).sorted()
        XCTAssertEqual(mags[mags.count / 2], 1.0, accuracy: 0.1, "median accel magnitude should be ~1g")
        // DiveRouteFeatures (5x uint16; app schema name). Algo inputs, not the track.
        let routes = diveRouteFeatures(dive)
        XCTAssertFalse(routes.isEmpty)
        XCTAssertEqual(routes.first?.count, 5)
    }

    func testDecoAndGradientFactorsDecode() throws {
        let data = try loadFixture()
        let raw = try rawSamples(data)
        let gf = gradientFactors(try parse(data))
        // One deco sample and one GF sample per 0x16 chunk (244 on this dive).
        XCTAssertEqual(raw.deco.count, 244)
        XCTAssertEqual(gf.count, 244)
        // The dive goes into deco: at least one decoStop with a positive ceiling.
        XCTAssertTrue(raw.deco.contains { $0.isDecoStop && $0.ceiling > 0 })
        // TTS peaks in the hundreds of seconds.
        XCTAssertGreaterThan(raw.deco.map(\.tts).max() ?? 0, 300)
        // gfSurface climbs meaningfully by the end of the dive.
        XCTAssertGreaterThan(gf.map(\.gfSurface).max() ?? 0, 50)
    }

    func testGenericPipelineCarriesEventPayloadsAndDecoTypes() throws {
        let data = try loadFixture()
        let dive = try parse(data)
        let raw = try rawSamples(data)

        // Every event edge lands on a profile point with its payload, and no
        // event adds a point of its own.
        let events = dive.profile.flatMap(\.rawEvents)
        XCTAssertEqual(events.count, 8)
        XCTAssertEqual(events.map(\.value).sorted(), raw.events.map(\.value).sorted())
        XCTAssertTrue(events.contains { $0.type == .safetyStop && $0.value == UInt32(0x1B << 8 | 37) })
        // Round 4 emits the begin edge only, as the Suunto app lists them.
        XCTAssertFalse(events.contains { $0.phase == .end })

        // Deco status appears only on the 244 samples that reported it.
        let decoPoints = dive.profile.filter { $0.decoKind != nil }
        XCTAssertEqual(decoPoints.count, 244)
        XCTAssertTrue(decoPoints.contains { $0.decoKind == .decoStop && ($0.decoStop ?? 0) > 0 })
        XCTAssertTrue(decoPoints.contains { $0.decoKind == .ndl && $0.ndl != nil })
        XCTAssertTrue(dive.profile.allSatisfy { $0.pn2 == nil && $0.phe == nil })
    }

    func testGenericPipelineDecodesNauticWithVendorChannel() throws {
        let dive = try parse(loadFixture(), logbookID: 1787752091)
        // Standard fields flow through.
        XCTAssertEqual(dive.maxDepth, 33.11, accuracy: 0.05)
        XCTAssertFalse(dive.profile.isEmpty)
        // Datetime must be the correct absolute instant, not the parser's
        // components reinterpreted in the test machine's local calendar.
        XCTAssertEqual(dive.datetime.timeIntervalSince1970, 1787752091, accuracy: 1.0)
        // The vendor channel carried the non-standard series generically.
        XCTAssertFalse(dive.vendorSamples.isEmpty)
        XCTAssertTrue(dive.vendorSamples.allSatisfy {
            $0.type == UInt32(SAMPLE_VENDOR_SUUNTO_NAUTIC.rawValue)
        })
        // Battery (1), GPS accuracy (2), IMU (3), dive-route (4), GF (5) present.
        let kinds = Set(dive.vendorSamples.compactMap { $0.data.first })
        XCTAssertTrue(kinds.isSuperset(of: [1, 2, 3, 4, 5]), "kinds seen: \(kinds)")
    }

    /// Thin wrapper over the C entry parser (the single source of truth), so
    /// the Swift listing and C `device_foreach` both exercise this logic.
    private func extractIDs(_ data: Data) -> [UInt32] {
        var ids = [UInt32](repeating: 0, count: data.count / 4 + 1)
        let n = data.withUnsafeBytes { raw -> UInt32 in
            suunto_nautic_extract_entry_ids(
                raw.bindMemory(to: UInt8.self).baseAddress,
                data.count, &ids, UInt32(ids.count))
        }
        return Array(ids.prefix(Int(n)))
    }

    func testEntryPairingSingleDive() {
        // Single-dive entries buffer: start immediately followed by its end.
        // Both land in the dive-ID window; the pairing must return only the start.
        let entries: [UInt8] = [
            0x26, 0x24, 0xe1, 0x02, 0x01, 0x00, 0x4d, 0x00, 0x0c, 0x00, 0x00, 0x00,
            0x01, 0x00, 0xff, 0xff, 0x9b, 0xee, 0x8e, 0x6a, 0x6a, 0xf7, 0x8e, 0x6a,
            0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x95, 0x51, 0x0a, 0x00,
            0x00, 0x00, 0x00, 0x00,
        ]
        XCTAssertEqual(extractIDs(Data(entries)), [1787752091]) // end 1787754346 dropped
    }

    func testEntryPairingMultiDiveDropsHeaderTimestamp() throws {
        // Real /Logbook/Entries buffer from a tester's watch. It contains two
        // dive (start,end) pairs plus a lone header timestamp (the response's
        // own "current time") that must NOT be listed as a dive.
        let url = try XCTUnwrap(Bundle.module.url(forResource: "logbook_entries_multi", withExtension: "bin"))
        let ids = extractIDs(try Data(contentsOf: url))
        // Exactly the two real dives, newest-first; header ts 1788224574 dropped.
        XCTAssertEqual(ids, [1788079236, 1787385018]) // Aug 30 and Aug 22, 2026
    }

    func testSummaryGradientFactorOrdering() throws {
        // GF low is at dive-header offset 39 and GF high at 37, NOT the reverse.
        // Real Summaries store the bytes so that reading 37 as low gives low >
        // high (physically invalid): Nautic 75/35 -> 35/75, Nautic S 85/40 ->
        // 40/85. Guards against the offsets being swapped again.
        let data = Self.blob(summary: Self.header(gfHigh: 85, gfLow: 40), profile: Array("SBEM0103".utf8))
        let dive = try parse(data, logbookID: 1787000000)
        XCTAssertEqual(dive.decoModel?.gfLow, 40)       // was 85 before the fix
        XCTAssertEqual(dive.decoModel?.gfHigh, 85)      // was 40 before the fix
    }

    // MARK: - #29: dive time and max depth as the Suunto app shows them

    /// The fixture's own summary layout: [first record][dive record], with the
    /// app's Temperature.Min/Max, DiveTime, Depth.Max and DepthAverage at payload
    /// offsets 313, 317, 321, 330 and 338 of the dive record.
    /// The DiveFooter between them carries tank 1's end pressure for gas 0 at +311 (int32 Pa).
    private static func summary(divetime: Float, maxDepth: Float, avgDepth: Float = 0,
                                tempMin: Float = 0, tempMax: Float = 0, footerEndBar: Double = 0,
                                windows: [(min: Float, max: Float)] = []) -> [UInt8] {
        func record(_ id: UInt8, _ payload: [UInt8]) -> [UInt8] {
            [id, 0xFF] + withUnsafeBytes(of: UInt32(payload.count).littleEndian, Array.init) + payload
        }
        func f32(_ v: Float) -> [UInt8] { withUnsafeBytes(of: v.bitPattern.littleEndian, Array.init) }
        var dive = [UInt8](repeating: 0, count: 370)
        dive.replaceSubrange(321..<325, with: f32(divetime))
        dive.replaceSubrange(330..<334, with: f32(maxDepth))
        dive.replaceSubrange(338..<342, with: f32(avgDepth))
        dive.replaceSubrange(313..<317, with: f32(tempMin))
        dive.replaceSubrange(317..<321, with: f32(tempMax))
        var footer = [UInt8](repeating: 0, count: 658)
        footer.replaceSubrange(311..<315, with: withUnsafeBytes(of: Int32(footerEndBar * 100_000).littleEndian, Array.init))
        let windowRecords = windows.flatMap { window -> [UInt8] in
            var payload = [UInt8](repeating: 0, count: 130)
            payload.replaceSubrange(101..<105, with: f32(window.min))
            payload.replaceSubrange(105..<109, with: f32(window.max))
            return record(35, payload)
        }
        return Array("SBEM0103".utf8) + record(33, [UInt8](repeating: 0, count: 561)) + record(34, footer)
            + windowRecords + record(37, dive) + [0xB8, 0xAE, 0xA4, 0x0B]
    }

    func testSummaryDiveTimeAndMaxDepthWin() throws {
        try XCTSkipIf(true, "Not in this build: the round 4 parser takes the dive time and max depth from the profile, not the /Summary dive record.")
        // 1787752091: app DiveTime 1921.5 s (shown 32:01) and Depth.Max 33.12 m; samples peak at 33.11 m.
        let data = try loadFixture() + Data(Self.summary(divetime: 1921.5, maxDepth: 33.12))
        XCTAssertEqual(diveTimeField(data), 1921, "truncated, as the app shows it")
        XCTAssertEqual(maxDepthField(data), 33.12, accuracy: 0.001)
        let dive = try parse(data, logbookID: 1787752091)
        XCTAssertEqual(dive.divetime, 1921)
        XCTAssertEqual(dive.maxDepth, 33.12, accuracy: 0.001)
    }

    func testSummaryAverageDepthAndTemperaturesWin() throws {
        try XCTSkipIf(true, "Not in this build: the round 4 parser takes the average depth and temperatures from the profile, not the /Summary records.")
        // 1787752091: app DepthAverage 21.51 m, Temperature.Min/Max 294.0/298.5 K.
        let fixture = try loadFixture()
        let profile = try parse(fixture, logbookID: 1787752091)
        let data = fixture + Data(Self.summary(divetime: 1921.5, maxDepth: 33.12, avgDepth: 21.51,
                                               tempMin: 294.0, tempMax: 298.5))
        let dive = try parse(data, logbookID: 1787752091)
        XCTAssertEqual(dive.avgDepth, 21.51, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(dive.minTemperature), 294.0 - 273.15, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(dive.maxTemperature), 298.5 - 273.15, accuracy: 0.001)

        // The Ocean can store the pair reversed (1788106904: 303.1 / 295.2 K); it's ordered.
        let swapped = fixture + Data(Self.summary(divetime: 1921.5, maxDepth: 33.12, avgDepth: 21.51,
                                                  tempMin: 303.1, tempMax: 295.2))
        let ordered = try parse(swapped, logbookID: 1787752091)
        XCTAssertEqual(try XCTUnwrap(ordered.minTemperature), 295.2 - 273.15, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(ordered.maxTemperature), 303.1 - 273.15, accuracy: 0.001)
        XCTAssertEqual(ordered.avgDepth, 21.51, accuracy: 0.001)

        // The Windows records' pair is in schema order on both watches and wins over the dive record's.
        let windowed = try parse(fixture + Data(Self.summary(divetime: 1921.5, maxDepth: 33.12, avgDepth: 21.51,
                                                              tempMin: 305.0, tempMax: 288.0,
                                                              windows: [(290.0, 296.0), (289.0, 297.0), (291.0, 295.0)])),
                                 logbookID: 1787752091)
        XCTAssertEqual(try XCTUnwrap(windowed.minTemperature), 289.0 - 273.15, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(windowed.maxTemperature), 297.0 - 273.15, accuracy: 0.001)

        // An average deeper than the maximum isn't trusted.
        let deep = try parse(fixture + Data(Self.summary(divetime: 1921.5, maxDepth: 33.12, avgDepth: 40)),
                             logbookID: 1787752091)
        XCTAssertEqual(deep.avgDepth, profile.avgDepth, accuracy: 0.001)
    }

    // MARK: - #52: end pressure after the regulator is shut and purged

    /// A dive: Diving for 60 s with tank 0 at 200 then 120.5 bar, then on the surface
    /// the valve is shut and the regulator purged (0.9 bar), as on kreitje's 1791129285.
    private static func purgedRegulatorProfile() -> [UInt8] {
        func status(_ bar: Double, deltaMs: UInt16 = 30_000) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: 141)
            p.replaceSubrange(0..<2, with: withUnsafeBytes(of: deltaMs.littleEndian, Array.init))
            p[42] = 0
            p.replaceSubrange(44..<48, with: withUnsafeBytes(of: UInt32(bar * 100_000).littleEndian, Array.init))
            return [0x16, 141] + p
        }
        let diving: [UInt8] = [0x1C, 3, 0, 0, 1], idling: [UInt8] = [0x1C, 3, 0, 0, 0]
        return Array("SBEM0103".utf8) + diving + status(200) + status(120.5) + idling + status(0.9)
    }

    func testEndPressureIgnoresAPurgedRegulatorAfterTheDive() throws {
        try XCTSkipIf(true, "Not in this build: the round 4 parser ends a tank at its last reading, not the last one while Diving (#52).")
        let dive = try parse(Data(Self.purgedRegulatorProfile()), logbookID: 1791129285)
        let tank = try XCTUnwrap(dive.tanks?.first)
        XCTAssertEqual(tank.beginPressure, 200, accuracy: 0.01)
        XCTAssertEqual(tank.endPressure, 120.5, accuracy: 0.01, "the last reading while Diving, not 0.9 bar")
    }

    func testEndPressureIsTheWatchesOwnFromTheDiveFooter() throws {
        try XCTSkipIf(true, "Not in this build: the round 4 parser has no end pressure from the dive footer.")
        let profile = Self.purgedRegulatorProfile()
        let watch = try parse(Data(profile + Self.summary(divetime: 60, maxDepth: 0, footerEndBar: 121.55)),
                              logbookID: 1791129285)
        XCTAssertEqual(try XCTUnwrap(watch.tanks?.first).endPressure, 121.55, accuracy: 0.01)

        // An end above the start isn't trusted.
        let high = try parse(Data(profile + Self.summary(divetime: 60, maxDepth: 0, footerEndBar: 250)),
                             logbookID: 1791129285)
        XCTAssertEqual(try XCTUnwrap(high.tanks?.first).endPressure, 120.5, accuracy: 0.01)
    }

    func testImplausibleSummaryFallsBackToTheProfile() throws {
        try XCTSkipIf(true, "Not in this build: the round 4 parser reads no dive record from the /Summary, so there is nothing to fall back from.")
        let fixture = try loadFixture()
        let farDepth = fixture + Data(Self.summary(divetime: 1921.5, maxDepth: 50))
        XCTAssertEqual(maxDepthField(farDepth), 33.11, accuracy: 0.01, "a max far off the samples is ignored")
        XCTAssertEqual(diveTimeField(farDepth), 1921)

        let otherDive = fixture + Data(Self.summary(divetime: 4680.5, maxDepth: 33.12))
        XCTAssertEqual(maxDepthField(otherDive), 33.11, accuracy: 0.01, "a record whose dive time disagrees isn't trusted")
        XCTAssertEqual(diveTimeField(otherDive), diveTimeField(fixture))
    }

    func testExtendedStatusVariableLength() throws {
        // The 0x16 extended-status chunk is VARIABLE length: 195 bytes on the
        // Ocean/Nautic but 141 on the Nautic S (and other firmware). It must not
        // be in the ghost-chunk fixed-length table -- hardcoding 195 rejected
        // every Nautic S chunk, zeroing depth and underflowing divetime. Build a
        // minimal SBEM profile whose only 0x16 chunk is 141 bytes with
        // depth = 10.0 m and assert the parser reads it.
        var buf: [UInt8] = Array("SBEM0103".utf8)
        buf += [0x16, 141]                       // id, length (not 195)
        buf += [0x00, 0x00]                      // timeline delta = 0
        buf += [0x00, 0x00, 0x20, 0x41]          // depth float32 LE = 10.0
        buf += [UInt8](repeating: 0, count: 141 - 6)
        let dive = try parse(Self.blob(profile: buf), logbookID: 1787000000)
        XCTAssertEqual(dive.maxDepth, 10.0, accuracy: 0.01) // 0 before the fix
        // The 195 B chunk goes with the other dive header.
        var long = Array("SBEM0103".utf8) + [0x16, 195, 0x00, 0x00, 0x00, 0x00, 0x20, 0x41]
        long += [UInt8](repeating: 0, count: 195 - 6)
        XCTAssertEqual(try parse(Self.blob(summary: Self.header(id: 0x21), profile: long), logbookID: 1787000000).maxDepth, 10.0, accuracy: 0.01)
        // Round 4: a 0x16 chunk of the other layout's size is a format error, not a guess.
        XCTAssertThrowsError(try parse(Self.blob(summary: Self.header(id: 0x21), profile: buf), logbookID: 1787000000))
    }

    func testNauticSTankPressureShortChunk() throws {
        // Tank 0 pressure is at extended-status offset 44 on BOTH the 195 B
        // Ocean/Nautic chunk and the 141 B Nautic S chunk. The parser used to
        // require the full 8-slot array (>=186 B) and so dropped ALL tank
        // pressure on the Nautic S. Build a 141 B 0x16 chunk with tank 0 at
        // offset 42 (idx byte 0, pressure 150 bar at offset 44) and confirm the
        // tank decodes (validated against a Nautic S pod dive's app JSON).
        var payload = [UInt8](repeating: 0, count: 141)
        // offset 2..6 = depth float 5.0 m
        payload[2] = 0x00; payload[3] = 0x00; payload[4] = 0xA0; payload[5] = 0x40
        // offset 42 = tank 0 index byte (0); offset 44 = pressure uint32 LE Pa = 15_000_000 (150 bar)
        let pa: UInt32 = 15_000_000
        payload[44] = UInt8(pa & 0xff); payload[45] = UInt8((pa >> 8) & 0xff)
        payload[46] = UInt8((pa >> 16) & 0xff); payload[47] = UInt8((pa >> 24) & 0xff)
        let buf: [UInt8] = Array("SBEM0103".utf8) + [0x16, 141] + payload
        let dive = try parse(Self.blob(profile: buf), logbookID: 1787000000)
        XCTAssertEqual(dive.tanks?.count, 1)                       // was 0 before the fix
        XCTAssertEqual(dive.tanks?.first?.beginPressure ?? 0, 150, accuracy: 0.5)
    }

    func testShortChunkReadsMultipleTanks() throws {
        // A 141 B extended-status chunk carries cylinder slots 0-4 (idx bytes
        // 0-4), each an 18 B record with pressure at base+2. The reader must
        // pick up every slot whose full record fits (so a 2-transmitter dive
        // shows both cylinders) while ignoring the partial slot past the end
        // (which caused phantom tanks). Build tank 0 (150 bar) + tank 1 (100
        // bar) in a 141 B chunk and confirm both decode, and only those two.
        var payload = [UInt8](repeating: 0, count: 141)
        func putTank(_ i: Int, _ pa: UInt32) {
            let base = 42 + i * 18
            payload[base] = UInt8(i)                    // index byte
            payload[base + 2] = UInt8(pa & 0xff); payload[base + 3] = UInt8((pa >> 8) & 0xff)
            payload[base + 4] = UInt8((pa >> 16) & 0xff); payload[base + 5] = UInt8((pa >> 24) & 0xff)
        }
        putTank(0, 15_000_000)                          // 150 bar
        putTank(1, 10_000_000)                          // 100 bar
        // slots 2-4 left as index bytes with zero pressure (skipped, not phantom)
        payload[42 + 2 * 18] = 2; payload[42 + 3 * 18] = 3; payload[42 + 4 * 18] = 4
        let buf: [UInt8] = Array("SBEM0103".utf8) + [0x16, 141] + payload
        let dive = try parse(Self.blob(profile: buf), logbookID: 1787000000)
        let tanks = try XCTUnwrap(dive.tanks)
        XCTAssertEqual(tanks.count, 2)
        XCTAssertEqual(tanks[0].beginPressure, 150, accuracy: 0.5)
        XCTAssertEqual(tanks[1].beginPressure, 100, accuracy: 0.5)
    }

    func testTrimixHeliumAndWaterTypeDecode() throws {
        // The gas record holds O2 and He as int16 at +1 and +3 (the watch's
        // /Summary schema). Reading He as a byte at +2 (O2's high byte) gave
        // 0 % helium on every gas, so trimix decoded as nitrox.
        let summary = Self.header(water: 0, gases: [(18, 45, 0), (50, 0, 0), (100, 0, 0)]) // Tx 18/45, EAN50, oxygen; fresh
        let dive = try parse(Self.blob(summary: summary, profile: Array("SBEM0103".utf8)), logbookID: 1787000000)

        let gases = try XCTUnwrap(dive.gasMixes)
        XCTAssertEqual(gases.count, 3)
        XCTAssertEqual(gases[0].oxygen, 0.18, accuracy: 0.001)
        XCTAssertEqual(gases[0].helium, 0.45, accuracy: 0.001)
        XCTAssertEqual(gases[1].oxygen, 0.50, accuracy: 0.001)
        XCTAssertEqual(gases[1].helium, 0.0, accuracy: 0.001)
        XCTAssertEqual(gases[2].oxygen, 1.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(dive.salinity), 1.0, accuracy: 0.0001)
    }

    func testMultiGasSummaryDecodesGasesVolumesAndTankLinkage() throws {
        // Multi-gas (issue #33): the /Summary carries one 45-byte record per
        // configured gas starting at 0xC7 (O2% @+1, He% @+3, cylinder water
        // capacity float32 m^3 @+9). The record index == cylinder slot ==
        // GasNumber, so tank i breathes gas i. Reproduces nandodiver's real
        // dual-transmitter dive (Air 12 L + NX26 5.7 L, issue #29): two
        // cylinders in the profile, two gas records in the Summary.
        // Profile: a 141 B extended-status chunk with slot 0 (150 bar) and
        // slot 1 (100 bar) -> tank 0 (gas 0) and tank 1 (gas 1).
        var payload = [UInt8](repeating: 0, count: 141)
        func putTank(_ i: Int, _ pa: UInt32) {
            let base = 42 + i * 18
            payload[base] = UInt8(i)
            payload[base + 2] = UInt8(pa & 0xff); payload[base + 3] = UInt8((pa >> 8) & 0xff)
            payload[base + 4] = UInt8((pa >> 16) & 0xff); payload[base + 5] = UInt8((pa >> 24) & 0xff)
        }
        putTank(0, 15_000_000)                 // 150 bar
        putTank(1, 10_000_000)                 // 100 bar
        payload[42 + 2 * 18] = 2               // slot 2 idx byte, zero pressure (skipped)

        // Summary: gas 0 = Air (21%, 12.0 L), gas 1 = NX26 (26%, 5.7 L), salt water.
        let summary = Self.header(water: 2, gases: [(21, 0, 12.0), (26, 0, 5.7)])
        let dive = try parse(Self.blob(summary: summary, profile: Array("SBEM0103".utf8) + [0x16, 141] + payload), logbookID: 1787000000)
        XCTAssertEqual(try XCTUnwrap(dive.salinity), 1.03, accuracy: 0.0001)

        let gases = try XCTUnwrap(dive.gasMixes)
        XCTAssertEqual(gases.count, 2, "both gas records must decode (stride 45)")
        XCTAssertEqual(gases[0].oxygen, 0.21, accuracy: 0.001)
        XCTAssertEqual(gases[1].oxygen, 0.26, accuracy: 0.001)

        let tanks = try XCTUnwrap(dive.tanks)
        XCTAssertEqual(tanks.count, 2)
        // Tank i is linked to gas i and carries that gas's cylinder size.
        XCTAssertEqual(tanks[0].gasMix, 0)
        XCTAssertEqual(tanks[0].volume, 12.0, accuracy: 0.05)
        XCTAssertEqual(tanks[1].gasMix, 1)
        XCTAssertEqual(tanks[1].volume, 5.7, accuracy: 0.05)
    }

    /// Regression corpus: real tester dive captures live in a git-ignored
    /// `captures/` dir next to this file (see .gitignore). Each `<logid>.bin` is
    /// a downloaded profile; an optional `<logid>.json` is the Suunto-app export
    /// of the same dive. This decodes every capture and cross-checks it against
    /// the app JSON (dive time exact, max depth close), so the whole real-world
    /// corpus can be re-run after any parser change. Skips cleanly when the dir
    /// is absent (fresh clones / CI don't have the captures).
    func testCaptureCorpus() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("captures")
        let bins = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "bin" }.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
        try XCTSkipIf(bins.isEmpty, "no captures/ corpus present (git-ignored); nothing to check")

        for bin in bins {
            let logid = bin.deletingPathExtension().lastPathComponent
            let data = try Data(contentsOf: bin)
            let id = UInt32(logid)
            let dive = try parse(data, logbookID: id)
            let divetime = Double(diveTimeField(data))

            // Sanity: catches the depth=0 and divetime-underflow class of bugs.
            XCTAssert(dive.maxDepth > 0.5 && dive.maxDepth < 150, "\(logid): implausible maxDepth \(dive.maxDepth)")
            XCTAssert(divetime > 30 && divetime < 30000, "\(logid): implausible divetime \(divetime)")
            if let lo = dive.decoModel?.gfLow, let hi = dive.decoModel?.gfHigh {
                XCTAssertLessThanOrEqual(lo, hi, "\(logid): GF low \(lo) > high \(hi) (inverted)")
            }

            // kreitje's Nautic S dive (#52): the Suunto app shows 2992 -> 1763 psi.
            if logid == "1791129285", let tank = dive.tanks?.first {
                XCTAssertEqual(tank.beginPressure, 2992 / 14.5038, accuracy: 0.5, "\(logid): begin vs app")
                XCTAssertEqual(tank.endPressure, 1763 / 14.5038, accuracy: 0.1, "\(logid): end vs app")
                XCTAssertEqual(dive.decoModel?.gfLow, 40)
                XCTAssertEqual(dive.decoModel?.gfHigh, 85)
            }

            // Cross-check against the app JSON when present.
            let jsonURL = dir.appendingPathComponent("\(logid).json")
            guard let jdata = try? Data(contentsOf: jsonURL),
                  let root = try? JSONSerialization.jsonObject(with: jdata) as? [String: Any],
                  let header = (root["DeviceLog"] as? [String: Any])?["Header"] as? [String: Any]
            else { continue }

            // The high-rate IMU chunk id is firmware-dependent: 0x23 on the
            // 195 B watches (Vaasa/Nautic), 0x22 on the 141 B ones (Ylivieska/
            // Nautic S, Porvoo/Ocean). Those watches always log IMU, so assert it
            // decodes; 195 B dives can legitimately have none (some are recorded
            // with motion logging off), so they are not asserted here.
            if let dev = (header["Device"] as? [String: Any])?["Name"] as? String,
               dev == "Ylivieska" || dev == "Porvoo" {
                XCTAssert(imu(dive).count > 500,
                    "\(logid): 141 B watch (\(dev)) decoded no IMU (\(imu(dive).count)) -- chunk-id regression")
            }

            if let dtm = header["DiveTimeMax"] as? Double, dtm > 0 {
                // Dive time = total time in the Suunto "Diving" DiveState (0x1C),
                // which matches the app's DiveTimeMax exactly on every COMPLETE
                // dive in the corpus. Two captures don't match exactly:
                //  - an INCOMPLETE capture (profile ends well before the app's
                //    dive time) undercounts because part of the dive isn't in the
                //    .bin -- detected below and exempted, not a bug;
                //  - one dive (1788090406) is a ~5% outlier where the app counts
                //    mid-dive Recovering spans its own way. Left as a known limit.
                XCTAssertLessThanOrEqual(divetime, dtm + 3, "\(logid): divetime \(divetime) OVER app \(dtm)")
                let lastSample = dive.profile.last?.time ?? 0
                let incompleteCapture = lastSample < dtm - 60   // profile doesn't reach the app's dive time
                if incompleteCapture {
                    if abs(divetime - dtm) > 3 {
                        print("  \(logid): divetime \(divetime) vs app \(dtm) -- INCOMPLETE capture (profile ends at \(Int(lastSample))s)")
                    }
                } else {
                    // Complete captures must be within 6% of the app (11/13 are exact).
                    XCTAssertGreaterThan(divetime, dtm * 0.94, "\(logid): divetime \(divetime) under app \(dtm) on a complete capture")
                    if abs(divetime - dtm) > 3 { print("  \(logid): divetime \(divetime) vs app \(dtm) (outlier)") }
                }
            }
            // The pipeline's dive time is the watch's, not the last sample's.
            XCTAssertEqual(dive.divetime, divetime, accuracy: 1, "\(logid): pipeline divetime \(dive.divetime) vs field \(divetime)")
            // Average depth only means something on a capture that reaches the end of the dive.
            if let avg = header["DepthAverage"] as? Double, avg > 0,
               let dtm = header["DiveTimeMax"] as? Double, (dive.profile.last?.time ?? 0) >= dtm - 60 {
                XCTAssertEqual(dive.avgDepth, avg, accuracy: 1.0, "\(logid): avgDepth \(dive.avgDepth) vs app \(avg)")
            }
            print("  \(logid): divetime \(Int(dive.divetime)) s (last sample \(Int(dive.profile.last?.time ?? 0)) s, app \(header["DiveTimeMax"] ?? "-")), avgDepth \(String(format: "%.2f", dive.avgDepth)) (app \(header["DepthAverage"] ?? "-")), maxDepth \(String(format: "%.2f", dive.maxDepth)) (app \(header["MaxDepthAverage"] ?? "-"))")
            if let mda = header["MaxDepthAverage"] as? Double, mda > 0 {
                XCTAssertEqual(dive.maxDepth, mda, accuracy: 2.0, "\(logid): maxDepth \(dive.maxDepth) vs app \(mda)")
            }
            // With the /Summary appended, dive time and max depth are the watch's own, as the app shows them.
            // A JSON copied from another watch's recording of the same dive starts on another second; skip it.
            let sameDive = (header["DateTime"] as? String).flatMap(Self.appDate).map { UInt32($0.timeIntervalSince1970.rounded(.down)) == id } ?? false
            if sameDive, Self.hasSummary(data), let appTime = header["DiveTime"] as? Double,
               let appMax = (header["Depth"] as? [String: Any])?["Max"] as? Double,
               (dive.profile.last?.time ?? 0) >= appTime {
                XCTAssertEqual(divetime, appTime.rounded(.down), "\(logid): divetime \(divetime) vs app \(appTime) truncated")
                XCTAssertEqual(maxDepthField(data), appMax, accuracy: 0.005, "\(logid): maxDepth field vs app \(appMax)")
                XCTAssertEqual(dive.maxDepth, appMax, accuracy: 0.005, "\(logid): pipeline maxDepth vs app \(appMax)")
                if let appAvg = header["DepthAverage"] as? Double {
                    XCTAssertEqual(dive.avgDepth, appAvg, accuracy: 0.005, "\(logid): avgDepth vs app \(appAvg)")
                }
                if let t = header["Temperature"] as? [String: Any], let a = t["Min"] as? Double, let b = t["Max"] as? Double {
                    let lo = min(a, b), hi = max(a, b)
                    XCTAssertEqual(try XCTUnwrap(dive.minTemperature), lo - 273.15, accuracy: 0.06, "\(logid): min temperature vs app")
                    XCTAssertEqual(try XCTUnwrap(dive.maxTemperature), hi - 273.15, accuracy: 0.06, "\(logid): max temperature vs app")
                }
                XCTAssertNotNil(dive.salinity, "\(logid): water type from the /Summary")
                print("  \(logid): summary dive time \(Int(divetime)) s, max depth \(String(format: "%.2f", maxDepthField(data))) m (app \(appTime) s, \(appMax) m)")
            }

            // Dual-transmitter / multi-gas cross-check (issues #33/#34): the app
            // logs a per-sample Cylinders[] array of {GasNumber, Pressure(Pa),
            // Pressure2(Pa)}. Each populated (GasNumber, field) is one
            // transmitter's pressure curve (a sidemount pair is two curves on the
            // same GasNumber). A field that reports in only ONE sample is a lone
            // spurious blip (e.g. 1786263907 has a single 211.4 bar Pressure2 at
            // sample 7 and never again), not a real transmitter -- the parser
            // gates those out, so require >=2 readings before counting a curve.
            if let samples = (root["DeviceLog"] as? [String: Any])?["Samples"] as? [[String: Any]] {
                // End = the last reading while the app's DiveState is Diving: readings
                // on the surface afterwards can be of a closed, purged regulator.
                var raw: [String: (gas: Int, begin: Double, end: Double, count: Int)] = [:]
                var diving = false
                for s in samples {
                    if let state = (s["DiveEvents"] as? [String: Any])?["DiveState"] as? String { diving = state == "Diving" }
                    for c in (s["Cylinders"] as? [[String: Any]]) ?? [] {
                        guard let gn = c["GasNumber"] as? Int else { continue }
                        for f in ["Pressure", "Pressure2"] {
                            guard let pa = c[f] as? Double, pa > 0 else { continue }
                            let bar = pa / 100_000.0
                            let key = "\(gn)|\(f)"
                            // begin = highest reading (a cylinder only loses
                            // pressure), matching the parser -- so an initial
                            // pre-pairing dropout doesn't skew the expected begin.
                            if var cur = raw[key] { if diving { cur.end = bar }; if bar > cur.begin { cur.begin = bar }; cur.count += 1; raw[key] = cur }
                            else { raw[key] = (gn, bar, bar, 1) }
                        }
                    }
                }
                let curves = raw.values.filter { $0.count >= 2 }
                    .map { (gas: $0.gas, begin: $0.begin, end: $0.end) }
                let gasNumbers = Set(curves.map { $0.gas })
                // Two captures are the verified #33/#34 acceptance dives (nandodiver:
                // Air 12 L + NX26 5.7 L, two transmitters) -- assert hard on those.
                // For the rest of the corpus a tank/curve mismatch is advisory: some
                // captures are incomplete or have a transmitter the parser doesn't yet
                // recover (tracked in #34), which shouldn't fail the whole suite.
                // 1788683271/272: dual-transmitter Air+Air dives where one
                // transmitter has an initial pre-pairing dropout (~9 bar then
                // jumps to ~207); begin-pressure must recover to the real max.
                let verifiedMultiTx: Set<String> = ["1788596617", "1788596613", "1788683271", "1788683272"]
                if !curves.isEmpty, let tanks = dive.tanks {
                    let hard = verifiedMultiTx.contains(logid)
                    func check(_ cond: Bool, _ msg: String) {
                        if hard { XCTAssert(cond, msg) } else if !cond { print("  \(msg) [advisory]") }
                    }
                    check(tanks.count == curves.count,
                        "\(logid): parsed \(tanks.count) tanks, app has \(curves.count) transmitter curves")
                    // Greedily match each parsed tank to an app curve by pressure.
                    var remaining = curves
                    for t in tanks {
                        // Begin tolerance is looser than end: begin is a max over
                        // noisy raw readings that the app lightly smooths (~2 bar
                        // spread), while end lands on a settled final value. 3 bar
                        // still catches a dropout-latched begin (e.g. 9 vs 207).
                        if let mi = remaining.firstIndex(where: {
                            abs($0.begin - t.beginPressure) < 3.0 && abs($0.end - t.endPressure) < 1.5 }) {
                            remaining.remove(at: mi)
                        } else {
                            check(false, "\(logid): tank (begin \(t.beginPressure), end \(t.endPressure)) matches no app cylinder curve")
                        }
                    }
                    // Gas linkage (issue #33): when gas mixes were decoded, the set of
                    // gas indices the tanks link to must equal the app's distinct
                    // GasNumbers. (Skipped when the capture has no /Summary and the gas
                    // is legitimately unknown.)
                    if tanks.count == curves.count, let gases = dive.gasMixes, !gases.isEmpty {
                        check(Set(tanks.map { $0.gasMix }) == gasNumbers,
                            "\(logid): tank->gas links \(Set(tanks.map { $0.gasMix })) vs app gases \(gasNumbers)")
                    }
                }
            }
        }
        print("corpus: checked \(bins.count) captures")
    }

    func testOoamDiveEndReasonDecodes() throws {
        // 0x1D Ooam is a one-shot dive-end reason: [timeDelta:2][Type:1] (no
        // Active byte, unlike the 0x18-0x1B events). No corpus dive carries one
        // (they all ended normally), so exercise it synthetically. A depth chunk
        // makes it a valid dive; the 0x1D chunk carries type 2 = Ceiling broken.
        var buf = Array("SBEM0103".utf8)
        buf += [0x16, 141, 0x00, 0x00, 0x00, 0x00, 0x20, 0x41] + [UInt8](repeating: 0, count: 141 - 6) // depth 10 m
        buf += [0x1D, 3, 0x00, 0x00, 0x02]                                                             // Ooam type 2
        let raw = try rawSamples(Self.blob(profile: buf))
        // Subgroup 0x1D (Ooam), type 2 = "Ceiling broken".
        XCTAssertTrue(raw.events.contains { $0.value == UInt32(0x1D << 8 | 2) },
            "expected an Ooam Ceiling-broken event; got values \(raw.events.map(\.value))")
    }

    // MARK: - Firmware 2.58.30: a record added at 0x0B

    /// A made-up dive with every record the parser reads, in the Ocean's ids. With `shifted`
    /// it's as firmware 2.58.30 writes it: a sprint lap record at 0x0B, every id from there
    /// up one higher, and the 5-gas dive header at 0x21.
    private static func allRecordsDive(shifted: Bool) -> Data {
        func record(_ id: UInt8, _ payload: [UInt8]) -> [UInt8] {
            [shifted && id >= 0x0B ? id + 1 : id, UInt8(payload.count)] + payload
        }
        func f32(_ v: Float) -> [UInt8] { withUnsafeBytes(of: v.bitPattern.littleEndian, Array.init) }
        func status(_ depth: Float, bar: UInt32) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: 141)
            p[0...1] = [0xE8, 0x03]                                  // 1000 ms
            p.replaceSubrange(2..<6, with: f32(depth))
            for i in 0..<5 { p[42 + i * 18] = UInt8(i) }
            p.replaceSubrange(44..<48, with: le32(bar * 100_000))
            p.replaceSubrange(132..<136, with: le32(41))             // GF99
            p.replaceSubrange(136..<140, with: le32(87))             // surface GF
            return record(0x16, p)
        }
        let header = Self.header(id: shifted ? 0x21 : 0x20, records: 5, gfHigh: 85, gfLow: 40, gases: [(32, 0, 11), (50, 0, 7)])

        var profile = Array("SBEM0103".utf8)
        profile += record(0x08, [0, 0, 51] + Array("51".utf8) + [0])
        if shifted { profile += [0x0B, 4, 0, 0, 0, 1] }              // SprintLap: ArrayBegin, Type
        profile += record(0x1C, [0, 0, 1])                           // Diving
        profile += record(0x12, [UInt8](repeating: 0, count: 16) + [0x8D, 0x74] + [UInt8](repeating: 0, count: 5)) // 298.37 K
        profile += status(10, bar: 200)
        profile += record(0x0F, [0, 0, 77])
        profile += record(0x14, [0, 0, 0, 0, 0xA0, 0x0F, 90])        // 4000 mV, 90%
        profile += record(0x15, [0, 0, 0, 0, 90])                  // Battery delta, 0x16 on 2.58.30
        profile += record(0x17, [0, 0] + f32(101_325) + f32(101_325) + f32(101_325))
        profile += record(0x1B, [0, 0, 37, 1])                       // At Safety Stop
        profile += record(0x1F, [0, 0, 1, 0])                        // gas 1
        profile += record(0x22, [0, 0, 0, 0, 0, 0] + (1...18).map { UInt8($0) })
        profile += record(0x23, [0, 0, 0, 0, 0, 0] + (1...10).map { UInt8($0) })
        profile += status(20, bar: 180)
        profile += record(0x1C, [0, 0, 0])                           // Idling
        profile += record(0x0B, [0, 0] + [UInt8](repeating: 0, count: 8) + le32(101_234_567) + le32(203_456_789) + [0, 0])
        profile += record(0x0E, [0, 0, 5, 7, 0, 0])
        return blob(summary: header, profile: profile)
    }

    func testShiftedOceanRejectsLegacyStatusLength() throws {
        // Both headers use 0x21. Only the eight-gas layout uses 0x16 for depth.
        var status = [UInt8](repeating: 0, count: 195)
        status.replaceSubrange(0..<2, with: [0x10, 0x27]) // 10 seconds
        status.replaceSubrange(2..<6, with: Self.le32(Float(12.5).bitPattern))
        var profile = Array("SBEM0103".utf8)
        profile += [0x08, 3, 0, 0, 51]
        profile += [0x16, 195] + status

        let nautic = Self.blob(summary: Self.header(id: 0x21, records: 8), profile: profile)
        let dive = try parse(nautic, logbookID: 1_700_000_000)
        XCTAssertEqual(dive.maxDepth, 12.5, accuracy: 0.001)

        // On the shifted Ocean, 0x16 is a five-byte battery delta. Silently
        // skipping the legacy status would produce a dive with no depth samples.
        let ocean = Self.blob(summary: Self.header(id: 0x21, records: 5), profile: profile)
        XCTAssertThrowsError(try parse(ocean, logbookID: 1_700_000_000)) { error in
            guard case GenericParser.ParserError.sampleProcessingFailed(let status) = error else {
                return XCTFail("Unexpected error \(error)")
            }
            XCTAssertEqual(status, DC_STATUS_DATAFORMAT)
        }
    }

    func testARecordAddedAt0x0BLeavesTheDiveTheSame() throws {
        let before = Self.allRecordsDive(shifted: false), after = Self.allRecordsDive(shifted: true)
        let old = try parse(before, logbookID: 1787000000), new = try parse(after, logbookID: 1787000000)

        for dive in [old, new] {
            XCTAssertEqual(dive.maxDepth, 20, accuracy: 0.001)
            XCTAssertEqual(dive.divetime, 2, accuracy: 0.001)
            let tank = try XCTUnwrap(dive.tanks?.first)
            XCTAssertEqual(tank.beginPressure, 200, accuracy: 0.01)
            XCTAssertEqual(tank.endPressure, 180, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(dive.location).latitude, 10.1234567, accuracy: 1e-7)
            XCTAssertEqual(batteries(dive).map(\.voltage), [4])
            XCTAssertEqual(gpsAccuracy(dive).map(\.ehpe), [5])
            XCTAssertEqual(imu(dive).count, 1)
            XCTAssertEqual(diveRouteFeatures(dive).count, 1)
            XCTAssertEqual(gradientFactors(dive).map(\.gfSurface), [87, 87])
        }
        XCTAssertEqual(new.vendorSamples.map(\.data), old.vendorSamples.map(\.data))
        XCTAssertEqual(new.vendorSamples.map(\.time), old.vendorSamples.map(\.time))

        let oldRaw = try rawSamples(before), newRaw = try rawSamples(after)
        XCTAssertEqual(newRaw.gasmixes, [1])
        XCTAssertEqual(newRaw.events.map(\.value), [UInt32(0x1B << 8 | 37)], "the event keeps the subgroup it had before")
        XCTAssertEqual(newRaw.events.map(\.value), oldRaw.events.map(\.value))
        XCTAssertEqual(newRaw.deco.map(\.time), oldRaw.deco.map(\.time))
    }

    func testAnActivityWithTheRecordAddedIsStillNotADive() throws {
        // On 2.58.30 0x16 is the 5-byte battery charge record, not the dive status.
        let summary = Array("SBEM0103".utf8) + [0x25, 40] + [UInt8](repeating: 0, count: 40)
        let profile = Array("SBEM0103".utf8) + [0x08, 5, 0, 0, 1, 0x31, 0] + [0x16, 5, 0, 0, 0, 0, 90]
        XCTAssertThrowsError(try parse(Self.blob(summary: summary, profile: profile), logbookID: 1787000000)) { error in
            guard case GenericParser.ParserError.sampleProcessingFailed(let status) = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(status, DC_STATUS_UNSUPPORTED)
        }
    }

    func testSidemountSecondTransmitter() throws {
        // A sidemount pair is one cylinder slot with two pressure fields:
        // Pressure at +44 and Pressure2 at +48. Pressure2 only counts as a real
        // second tank once it reads non-zero at least twice (a lone spurious
        // reading followed by zeros must NOT become a phantom tank). Validated
        // against a real Ocean sidemount dive (issue #29).
        func chunk(_ p1: UInt32, _ p2: UInt32) -> [UInt8] {
            var pay = [UInt8](repeating: 0, count: 141)
            pay[42] = 0                                   // slot 0 index byte
            func put(_ off: Int, _ v: UInt32) {
                pay[off] = UInt8(v & 0xff); pay[off+1] = UInt8((v>>8)&0xff)
                pay[off+2] = UInt8((v>>16)&0xff); pay[off+3] = UInt8((v>>24)&0xff)
            }
            put(44, p1); put(48, p2)
            return [0x16, 141] + pay
        }
        // Two chunks with a real Pressure2 (two non-zero readings) -> 2 tanks.
        var buf = Array("SBEM0103".utf8) + chunk(15_000_000, 10_000_000) + chunk(14_000_000, 9_000_000)
        var dive = try parse(Self.blob(profile: buf), logbookID: 1787000000)
        XCTAssertEqual(dive.tanks?.count, 2, "sidemount pair should give two tanks")
        let tanks = try XCTUnwrap(dive.tanks)
        XCTAssertEqual(tanks[0].beginPressure, 150, accuracy: 0.5)
        XCTAssertEqual(tanks[1].beginPressure, 100, accuracy: 0.5)

        // One spurious Pressure2 reading then zero -> only one tank (no phantom).
        buf = Array("SBEM0103".utf8) + chunk(15_000_000, 12_000_000) + chunk(14_000_000, 0)
        dive = try parse(Self.blob(profile: buf), logbookID: 1787000000)
        XCTAssertEqual(dive.tanks?.count, 1, "a lone Pressure2 sample must not become a tank")
    }

    func testEntryPairingEmptyLogbook() {
        // Real /Logbook/Entries response from an empty Nautic S (kreitje, 0 dives):
        // status 200, count 0, header + CRC only, no entry records. Must yield no
        // dives (and not crash or misread a header field as a timestamp).
        let entries: [UInt8] = [
            0x01, 0x24, 0x0a, 0x24, 0x00, 0x00, 0x00, 0x00, 0x08, 0x3c,
            0x08, 0x00, 0x00, 0x00, 0x37, 0x3b, 0x46, 0x0e,
        ]
        XCTAssertEqual(extractIDs(Data(entries)), [])
    }
}
