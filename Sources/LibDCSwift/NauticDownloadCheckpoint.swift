import Foundation
import Clibdivecomputer
import LibDCBridge

/// Optional storage for a Nautic, Nautic S or Ocean's interrupted dive. The
/// callbacks run on the serial download queue with the open device's storage
/// key. Isolate this private data by account, verify its integrity before
/// returning it, and remove it on a nil save. Other drivers never call them.
public struct NauticDownloadCheckpoint: Sendable {
    private let load: @Sendable (String) -> Data?
    private let save: @Sendable (String, Data?) -> Void

    public init(load: @escaping @Sendable (String) -> Data?,
                save: @escaping @Sendable (String, Data?) -> Void) {
        self.load = load
        self.save = save
    }

    /// The driver's v1 buffer contains up to four little-endian records.
    /// Reject a torn or incompatible buffer before it reaches the C driver.
    /// The driver also checks id and listed length against the live watch,
    /// then re-reads its summary and validates the assembled stream.
    static func isValid(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        return data.withUnsafeBytes { raw in
            func number(_ at: Int) -> UInt32 {
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
            }
            var offset = 0
            var ids = Set<UInt32>()
            while offset < raw.count {
                guard ids.count < 4, raw.count - offset >= 12 else { return false }
                let id = number(offset)
                let listed = number(offset + 4)
                let kept = number(offset + 8)
                offset += 12
                guard id > 0, ids.insert(id).inserted, kept > 0, kept < listed,
                      Int(kept) <= raw.count - offset else { return false }
                offset += Int(kept)
            }
            return true
        }
    }

    /// One buffer per walk. It is detached before freeing, including on
    /// cancellation. Never fall through to another account's in-memory prefix.
    func withBuffer(on device: OpaquePointer, key: String, run: () -> dc_status_t) -> dc_status_t {
        guard dc_device_get_type(device) == DC_FAMILY_SUUNTO_NAUTIC else { return run() }
        _ = suunto_nautic_device_set_resume(device, nil)
        guard !key.isEmpty, let buffer = dc_buffer_new(0) else { return run() }
        defer {
            _ = suunto_nautic_device_set_resume(device, nil)
            dc_buffer_free(buffer)
        }
        if let stored = load(key), Self.isValid(stored) {
            let appended = stored.withUnsafeBytes { raw in
                dc_buffer_append(buffer, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
            }
            if appended == 0 { dc_buffer_clear(buffer) }
        }
        guard suunto_nautic_device_set_resume(device, buffer) == DC_STATUS_SUCCESS else { return run() }
        let result = run()
        let count = dc_buffer_get_size(buffer)
        if result != DC_STATUS_SUCCESS, count > 0, let bytes = dc_buffer_get_data(buffer) {
            let snapshot = Data(bytes: bytes, count: count)
            save(key, Self.isValid(snapshot) ? snapshot : nil)
        } else {
            save(key, nil)
        }
        return result
    }
}
