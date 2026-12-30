#if os(macOS)
import Foundation
import Clibdivecomputer

/// A pass-through over an opened iostream (a `dc_serial_open` port, say) that logs packets on `channel`, can record a `.dcrec`, and ends a blocked read, poll or sleep with `DC_STATUS_CANCELLED`; writes can't be interrupted (serial_posix blocks in select and tcdrain).
public final class TapStream: DCIOStreamBackend {
    /// The longest a blocked read, poll or sleep waits between cancel checks; half of 100 ms so a cancel lands within 100 ms.
    public static let cancelCheckMilliseconds: Int32 = 50
    /// While closing after a cancel or a timed-out read, the longest one read or poll waits, so a computer that stopped answering
    /// can't hold a driver's close for its full timeout.
    public static let closingReadLimitMilliseconds: Int32 = 500
    /// Before the close of a serial session a cancel cut a read short: the quiet that ends the drain, and the longest it runs.
    static let drainSilenceMilliseconds: Int32 = 100
    static let drainLimitMilliseconds: Int32 = 1000
    /// A paired classic-Bluetooth link's floor for a driver's positive read timeout: Subsurface's libdivecomputer gives Shearwater
    /// 12 s where upstream gives 3 s, and the RFCOMM link can still be settling when the first request goes out.
    public static let bluetoothReadTimeoutFloorMilliseconds: Int32 = 12_000

    /// The inner stream's transport, to open the tap's own stream with.
    public let transport: dc_transport_t
    /// `PacketEvent.channel` for this stream's packets.
    public let channel: String
    public let recorder: DCStreamRecorder?

    private var inner: OpaquePointer?
    private let cancelLock = NSLock()
    private var cancelCheck: (() -> Bool)?
    private var closing = false
    private var closingLimit: Int32?
    private var readCancelled = false
    private var readTimedOut = false
    private let readTimeoutFloor: Int32?
    private let coalescesInboundLog: Bool
    private var pendingInbound: [UInt8] = []
    private var received = 0
    private var timeout: Int32?
    private var innerTimeout: Int32?
    private var slicedReads = true

    /// Takes ownership of `inner`: `close()` closes it, and so does deinit if `close()` never ran. A positive timeout the driver
    /// sets is raised to `readTimeoutFloor` on the inner stream; recordings keep the driver's own value. With
    /// `coalescesInboundLog`, the packet log gets one inbound line per SLIP frame end (0xC0), 256 bytes, or the next write or
    /// close, instead of one per read (off BLE, Shearwater reads 1 byte a call); a recording still gets every read.
    public init(inner: OpaquePointer, channel: String? = nil, recorder: DCStreamRecorder? = nil,
                isCancelled: (() -> Bool)? = nil, readTimeoutFloor: Int32? = nil, coalescesInboundLog: Bool = false) {
        self.inner = inner
        self.readTimeoutFloor = readTimeoutFloor
        self.coalescesInboundLog = coalescesInboundLog
        transport = dc_iostream_get_transport(inner)
        self.channel = channel ?? DCRecording.name(of: transport)
        self.recorder = recorder
        cancelCheck = isCancelled
        // serial_posix starts at -1; for other streams the starting timeout is unknown, so reads go straight through until one is set.
        if transport == DC_TRANSPORT_SERIAL {
            timeout = -1
            innerTimeout = -1
        }
        recorder?.begin(transport: transport)
    }

    deinit {
        if let inner { dc_iostream_close(inner) }
    }

    /// While `isCancelled` returns true, reads, polls and sleeps give up with `DC_STATUS_CANCELLED`; nil clears it.
    public func setCancellation(_ isCancelled: (() -> Bool)?) {
        cancelLock.lock(); defer { cancelLock.unlock() }
        cancelCheck = isCancelled
    }

    /// For a driver's close: the cancel check is ignored and sleeps and writes run in full, as upstream never interrupts a close
    /// (Cressi Goa needs its 100 ms sleep for the quit to land). Once the session was cancelled or a read timed out, each read or
    /// poll waits at most `readLimit` ms; a clean close keeps the driver's own timeouts. On a serial port, when a cancel ended a
    /// read, the line is drained first (until 100 ms pass with nothing, for at most 1 s) and input purged, so the driver's quit
    /// isn't answered by the rest of a dump. `sessionCancelled` is whether the session was cancelled as its close began; nil
    /// asks the cancel check now, which a check on a session already released answers wrongly.
    public func beginClosing(sessionCancelled: Bool? = nil, readLimit: Int32 = TapStream.closingReadLimitMilliseconds) {
        let sessionCancelled = sessionCancelled ?? cancelled
        cancelLock.lock()
        closing = true
        closingLimit = sessionCancelled || readCancelled || readTimedOut ? max(readLimit, 1) : nil
        let drain = readCancelled && transport == DC_TRANSPORT_SERIAL
        cancelLock.unlock()
        if drain { drainInput() }
    }

    /// Bytes the inner stream has handed back so far: a link that never answered reads 0.
    public var bytesRead: Int {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return received
    }

    private var cancelled: Bool {
        cancelLock.lock()
        let check = closing ? nil : cancelCheck
        cancelLock.unlock()
        return check?() ?? false
    }

    private func note(_ status: dc_status_t) {
        guard status == DC_STATUS_CANCELLED || status == DC_STATUS_TIMEOUT else { return }
        cancelLock.lock(); defer { cancelLock.unlock() }
        if status == DC_STATUS_CANCELLED { readCancelled = true } else { readTimedOut = true }
    }

    /// `timeout` capped by the closing limit: blocking becomes the limit, 0 stays a no-wait read.
    private func limited(_ timeout: Int32?) -> Int32? {
        cancelLock.lock()
        let limit = closingLimit
        cancelLock.unlock()
        guard let limit else { return timeout }
        guard let timeout else { return limit }
        if timeout == 0 { return 0 }
        return timeout < 0 ? limit : min(timeout, limit)
    }

    // MARK: - DCIOStreamBackend

    public func setTimeout(_ timeout: Int32) -> dc_status_t {
        let effective: Int32 = readTimeoutFloor.map { timeout > 0 ? max(timeout, $0) : timeout } ?? timeout
        let status = inner.map { dc_iostream_set_timeout($0, effective) } ?? DC_STATUS_IO
        if status == DC_STATUS_SUCCESS {
            self.timeout = effective
            innerTimeout = effective
        }
        recorder?.append(.setTimeout(timeout, status: status))
        return status
    }

    public func setBreak(_ value: UInt32) -> dc_status_t {
        let status = inner.map { dc_iostream_set_break($0, value) } ?? DC_STATUS_IO
        recorder?.append(.setBreak(value, status: status))
        return status
    }

    public func setDTR(_ value: UInt32) -> dc_status_t {
        let status = inner.map { dc_iostream_set_dtr($0, value) } ?? DC_STATUS_IO
        recorder?.append(.setDTR(value, status: status))
        return status
    }

    public func setRTS(_ value: UInt32) -> dc_status_t {
        let status = inner.map { dc_iostream_set_rts($0, value) } ?? DC_STATUS_IO
        recorder?.append(.setRTS(value, status: status))
        return status
    }

    public func getLines(_ value: inout UInt32) -> dc_status_t {
        var lines: UInt32 = 0
        let status = inner.map { dc_iostream_get_lines($0, &lines) } ?? DC_STATUS_IO
        value = lines
        recorder?.append(.getLines(value: lines, status: status))
        return status
    }

    public func getAvailable(_ value: inout Int) -> dc_status_t {
        var available = 0
        let status = inner.map { dc_iostream_get_available($0, &available) } ?? DC_STATUS_IO
        value = available
        recorder?.append(.getAvailable(value: available, status: status))
        return status
    }

    public func configure(_ configuration: DCSerialConfiguration) -> dc_status_t {
        let status = inner.map {
            dc_iostream_configure($0, configuration.baudrate, configuration.databits, configuration.parity,
                                  configuration.stopbits, configuration.flowcontrol)
        } ?? DC_STATUS_IO
        recorder?.append(.configure(configuration, status: status))
        return status
    }

    public func poll(_ timeout: Int32) -> dc_status_t {
        let status = cancellablePoll(timeout)
        recorder?.append(.poll(timeout: timeout, status: status))
        return status
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, actual: inout Int) -> dc_status_t {
        actual = 0
        let status: dc_status_t
        if inner == nil {
            status = DC_STATUS_IO
        } else if cancelled, transport != DC_TRANSPORT_USB {
            status = DC_STATUS_CANCELLED
        } else {
            // A raw USB stream takes its own cancel, after the rest of a dive it is mid-way through.
            status = cancellableRead(buffer, &actual)
        }
        note(status)
        if actual > 0 {
            cancelLock.lock()
            received += actual
            cancelLock.unlock()
        }
        if wantsBytes {
            let bytes = Array(UnsafeRawBufferPointer(rebasing: buffer[0..<actual]))
            logInbound(bytes, ended: status != DC_STATUS_SUCCESS)
            recorder?.append(.read(size: buffer.count, data: bytes, status: status))
        }
        return status
    }

    public func write(_ data: UnsafeRawBufferPointer, actual: inout Int) -> dc_status_t {
        var written = 0
        let status = inner.map { dc_iostream_write($0, data.baseAddress, data.count, &written) } ?? DC_STATUS_IO
        actual = written
        if wantsBytes {
            let bytes = Array(data)
            flushInboundLog()
            logPacket(.outbound, Array(bytes.prefix(written)))
            recorder?.append(.write(data: bytes, actual: written, status: status))
        }
        return status
    }

    public func ioctl(_ request: UInt32, _ data: UnsafeMutableRawBufferPointer) -> dc_status_t {
        let direction = DCRecording.ioctlDirection(request)
        let input = recorder != nil && direction.write ? Array(data) : []
        let status = inner.map { dc_iostream_ioctl($0, request, data.baseAddress, data.count) } ?? DC_STATUS_IO
        if let recorder {
            recorder.append(.ioctl(request: request, input: input, output: direction.read ? Array(data) : [], status: status))
        }
        return status
    }

    public func flush() -> dc_status_t {
        let status = inner.map { dc_iostream_flush($0) } ?? DC_STATUS_IO
        recorder?.append(.flush(status: status))
        return status
    }

    public func purge(_ direction: dc_direction_t) -> dc_status_t {
        let status = inner.map { dc_iostream_purge($0, direction) } ?? DC_STATUS_IO
        recorder?.append(.purge(direction, status: status))
        return status
    }

    public func sleep(_ milliseconds: UInt32) -> dc_status_t {
        let status = cancellableSleep(milliseconds)
        recorder?.append(.sleep(milliseconds: milliseconds, status: status))
        return status
    }

    public func close() -> dc_status_t {
        guard let inner else { return DC_STATUS_SUCCESS }
        flushInboundLog()
        self.inner = nil
        let status = dc_iostream_close(inner)
        recorder?.append(.close(status: status))
        return status
    }

    // MARK: - Cancellable waits

    private var wantsBytes: Bool { recorder != nil || Logger.shared.shouldShowRawData }

    private func logPacket(_ direction: PacketDirection, _ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        Logger.shared.logPacket(direction: direction, data: Data(bytes), channel: channel)
    }

    static let slipEnd: UInt8 = 0xC0
    static let coalescedLogLimit = 256

    private func logInbound(_ bytes: [UInt8], ended: Bool) {
        guard coalescesInboundLog else { return logPacket(.inbound, bytes) }
        pendingInbound += bytes
        if ended || bytes.contains(Self.slipEnd) || pendingInbound.count >= Self.coalescedLogLimit { flushInboundLog() }
    }

    private func flushInboundLog() {
        guard !pendingInbound.isEmpty else { return }
        let bytes = pendingInbound
        pendingInbound = []
        logPacket(.inbound, bytes)
    }

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    private static func deadline(after milliseconds: Int32) -> UInt64? {
        milliseconds > 0 ? now() + UInt64(milliseconds) * 1_000_000 : nil
    }

    /// Rounded up, so the slice that reaches the deadline doesn't spin on 0.
    private static func millisecondsLeft(_ deadline: UInt64) -> Int32 {
        let now = now()
        guard deadline > now else { return 0 }
        return Int32(clamping: (deadline - now + 999_999) / 1_000_000)
    }

    private static func slice(until deadline: UInt64?) -> Int32 {
        deadline.map { min(cancelCheckMilliseconds, millisecondsLeft($0)) } ?? cancelCheckMilliseconds
    }

    private static func expired(_ deadline: UInt64?) -> Bool {
        deadline.map { now() >= $0 } ?? false
    }

    private func setInnerTimeout(_ inner: OpaquePointer, _ value: Int32) -> dc_status_t {
        guard innerTimeout != value else { return DC_STATUS_SUCCESS }
        let status = dc_iostream_set_timeout(inner, value)
        if status == DC_STATUS_SUCCESS { innerTimeout = value }
        return status
    }

    /// A plain inner read, with the inner timeout put back to `timeout` first (slices leave it at 0).
    private func directRead(_ inner: OpaquePointer, _ buffer: UnsafeMutableRawBufferPointer, from start: Int,
                            timeout: Int32?, _ actual: inout Int) -> dc_status_t {
        if let timeout { _ = setInnerTimeout(inner, timeout) }
        var count = 0
        let rest = UnsafeMutableRawBufferPointer(rebasing: buffer[start...])
        let status = dc_iostream_read(inner, rest.baseAddress, rest.count, &count)
        actual = start + count
        return status
    }

    // Keeps serial_posix's rules: -1 blocks, 0 takes what is there, N ms is a deadline, a timeout keeps the partial count.
    private func cancellableRead(_ buffer: UnsafeMutableRawBufferPointer, _ actual: inout Int) -> dc_status_t {
        guard let inner else { return DC_STATUS_IO }
        let readTimeout = limited(timeout)
        guard slicedReads, let timeout = readTimeout, timeout != 0, buffer.count > 0 else {
            return directRead(inner, buffer, from: 0, timeout: readTimeout, &actual)
        }
        let deadline = Self.deadline(after: timeout)
        while true {
            let ready = dc_iostream_poll(inner, Self.slice(until: deadline))
            if ready == DC_STATUS_SUCCESS {
                guard setInnerTimeout(inner, 0) == DC_STATUS_SUCCESS else {
                    slicedReads = false
                    return directRead(inner, buffer, from: actual, timeout: remaining(deadline), &actual)
                }
                var count = 0
                let rest = UnsafeMutableRawBufferPointer(rebasing: buffer[actual...])
                let status = dc_iostream_read(inner, rest.baseAddress, rest.count, &count)
                actual += count
                // SUCCESS short of the size is a packet stream's one-report read: hand it back as is.
                if status != DC_STATUS_TIMEOUT { return status }
                if count == 0 {
                    // Ready but empty: an always-ready poll or end of file; a plain read handles both as the inner stream would.
                    slicedReads = false
                    return directRead(inner, buffer, from: actual, timeout: remaining(deadline), &actual)
                }
            } else if ready == DC_STATUS_UNSUPPORTED {
                slicedReads = false
                return directRead(inner, buffer, from: actual, timeout: actual == 0 ? timeout : remaining(deadline), &actual)
            } else if ready != DC_STATUS_TIMEOUT {
                return ready
            }
            if cancelled { return DC_STATUS_CANCELLED }
            if Self.expired(deadline) { return DC_STATUS_TIMEOUT }
        }
    }

    private func remaining(_ deadline: UInt64?) -> Int32 {
        deadline.map(Self.millisecondsLeft) ?? -1
    }

    private func cancellablePoll(_ requested: Int32) -> dc_status_t {
        guard let inner else { return DC_STATUS_IO }
        if cancelled { return DC_STATUS_CANCELLED }
        let timeout = limited(requested) ?? requested
        if timeout == 0 { return dc_iostream_poll(inner, 0) }
        let deadline = Self.deadline(after: timeout)
        while true {
            let status = dc_iostream_poll(inner, Self.slice(until: deadline))
            if status != DC_STATUS_TIMEOUT { return status }
            if cancelled { return DC_STATUS_CANCELLED }
            if Self.expired(deadline) { return DC_STATUS_TIMEOUT }
        }
    }

    /// Reads and drops what the computer still sends, then purges input; not recorded, since no driver asked for it.
    private func drainInput() {
        guard let inner, let deadline = Self.deadline(after: Self.drainLimitMilliseconds) else { return }
        var scratch = [UInt8](repeating: 0, count: 1024)
        var dropped = 0
        while !Self.expired(deadline) {
            let quiet = min(Self.drainSilenceMilliseconds, max(Self.millisecondsLeft(deadline), 1))
            guard dc_iostream_poll(inner, quiet) == DC_STATUS_SUCCESS, setInnerTimeout(inner, 0) == DC_STATUS_SUCCESS else { break }
            var count = 0
            let status = scratch.withUnsafeMutableBytes { dc_iostream_read(inner, $0.baseAddress, $0.count, &count) }
            dropped += count
            if count == 0 || (status != DC_STATUS_SUCCESS && status != DC_STATUS_TIMEOUT) { break }
        }
        let purged = dc_iostream_purge(inner, DC_DIRECTION_INPUT)
        logInfo("\(channel): dropped \(dropped) byte(s) a cancelled read left on the line before the driver's close (purge \(purged.rawValue))")
    }

    private func cancellableSleep(_ milliseconds: UInt32) -> dc_status_t {
        guard let inner else { return DC_STATUS_IO }
        var left = milliseconds
        repeat {
            if cancelled { return DC_STATUS_CANCELLED }
            let step = min(left, UInt32(Self.cancelCheckMilliseconds))
            let status = dc_iostream_sleep(inner, step)
            if status != DC_STATUS_SUCCESS { return status }
            left -= step
        } while left > 0
        return DC_STATUS_SUCCESS
    }
}
#endif
