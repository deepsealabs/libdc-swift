import Foundation

/// A single downloaded record and the inputs its parser used. Contains private
/// dive data. Store only in a protected local archive. Never attach to diagnostics.
/// Decode only archives written by the app, never arbitrary external files.
public struct DiveParserInput: Codable, Sendable {
    let bytes: Data
    public let family: DeviceConfiguration.DeviceFamily
    public let model: UInt32
    let number: Int
    public let fingerprint: Data?
    let fallbackDate: Date?
    let deviceTicks: UInt32?
    let hostTicks: Int64?
    let conversionOffset: Int

    /// Run the current decoder with the original clock, even after travel.
    /// No connection, fingerprint commit or new copy of the input is created.
    public func parse() throws -> DiveData {
        guard !bytes.isEmpty, bytes.count <= Int(UInt32.max),
              let zone = TimeZone(secondsFromGMT: conversionOffset),
              (deviceTicks == nil) == (hostTicks == nil) else {
            throw GenericParser.ParserError.invalidParameters
        }
        var clock: GenericParser.DeviceClock?
        if let deviceTicks, let hostTicks {
            clock = .init(devtime: deviceTicks, systime: hostTicks)
        }
        return try bytes.withUnsafeBytes { raw in
            guard let data = raw.bindMemory(to: UInt8.self).baseAddress else {
                throw GenericParser.ParserError.invalidParameters
            }
            return try GenericParser.parseDiveData(
                dcFamily: family.asDCFamily, model: model, diveNumber: number,
                diveData: data, dataSize: raw.count, fingerprint: fingerprint,
                fallbackDate: fallbackDate, clock: clock, timeZone: zone
            )
        }
    }
}
