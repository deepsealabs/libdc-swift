import Foundation
import CoreBluetooth
import Clibdivecomputer
import LibDCBridge
#if canImport(UIKit)
import UIKit
#endif

/// The flag the per-dive callback reads as its cancel switch.
protocol RetrievalFlagHolder: AnyObject {
    var isRetrievingLogs: Bool { get set }
}

extension CoreBluetoothManager: RetrievalFlagHolder {}

public class DiveLogRetriever {
    public class CallbackContext {
        var logCount: Int = 1
        let viewModel: DiveDataViewModel
        var lastFingerprint: Data?
        let deviceName: String
        let deviceUUID: String
        var deviceSerial: String?
        var deviceTypeFromLibDC: String?  // Exact device type string from libdivecomputer
        var hasNewDives: Bool = false
        /// Test seam standing in for `CoreBluetoothManager.isRetrievingLogs`.
        let isCancelled: () -> Bool
        /// Test seam: an isolated store instead of `DeviceStorage.shared`.
        let deviceStorage: DeviceStorage
        var devicePtr: UnsafeMutablePointer<device_data_t>?
        var hasDeviceInfo: Bool = false
        var storedFingerprint: Data?
        var isCompleted: Bool = false
        var fingerprintMatched: Bool = false  // Track if we stopped due to fingerprint match
        /// Dives that parsed to an empty/degenerate record (no profile
        /// samples, ~0 duration) and were skipped. On the Suunto NG family
        /// this is the signature of a contended BLE stream (the official
        /// Suunto app still holding the link): enumeration succeeds but the
        /// data payload comes back empty. Used at completion to withhold the
        /// fingerprint (so a clean retry re-downloads) and to signal the
        /// empty-read outcome instead of a false "no new dives".
        var emptyReadCount: Int = 0
        /// Fingerprints of the dives the parser rejected, newest first. They were downloaded but not delivered, so the
        /// fingerprint must not move past them, unless an earlier download rejected them too (see `settle`).
        var rejectedFingerprints: [Data] = []
        var rejectedCount: Int { rejectedFingerprints.count }
        /// Fingerprints of the dives delivered, so an earlier rejection of one is forgotten.
        var deliveredFingerprints: [Data] = []
        /// The first rejection's status, reported when the download itself went through.
        var rejectionStatus: dc_status_t = DC_STATUS_DATAFORMAT
        /// Logbook entries left out as not dives: the ones the parser reported and the ones the driver skipped.
        var nonDiveCount: Int = 0
        /// When false, a "download only new" toggle-off — skip loading/comparing
        /// against the stored fingerprint entirely so a full history re-download
        /// isn't cut short by the fingerprint match early-return below.
        let useFingerprint: Bool
        var retainParserInput = false
        /// Drivers report a callback stop as success; this keeps a host stop from passing as complete.
        var stoppedByHost = false
        /// A Suunto Nautic/Ocean stepped aside because another app, normally the Suunto app, started using the watch.
        var otherAppActive = false

        var detectedFamily: dc_family_t = DC_FAMILY_NULL
        var detectedModel: UInt32 = 0

        let policy: RetrievalPolicy
        /// The C lookup gave the device a stored fingerprint, so a walk that delivers nothing means no new dives.
        var deviceHadStoredFingerprint: Bool = false
        var hadStoredFingerprint: Bool { storedFingerprint != nil || deviceHadStoredFingerprint }
        /// Test seam: wraps a session dive's parse, given the dive's fingerprint.
        var parseHook: ParseHook?
        /// The session a session download runs on; nil for the `CBPeripheral` download.
        var session: DiveComputerSession?
        /// The session's computer, from DEVINFO.
        var identity: DiveComputerIdentity?
        private var descriptorCheck: (family: dc_family_t, model: UInt32, known: Bool)?

        init(viewModel: DiveDataViewModel, deviceName: String, deviceUUID: String, storedFingerprint: Data?, isCancelled: @escaping () -> Bool, deviceStorage: DeviceStorage = .shared, useFingerprint: Bool = true, policy: RetrievalPolicy = .legacy) {
            self.viewModel = viewModel
            self.deviceName = deviceName
            self.deviceUUID = deviceUUID
            self.storedFingerprint = storedFingerprint
            self.isCancelled = isCancelled
            self.deviceStorage = deviceStorage
            self.useFingerprint = useFingerprint
            self.policy = policy
        }

        /// A session parses with the hardware model when a descriptor knows it, else with the descriptor it opened.
        func sessionParseTarget() -> (family: dc_family_t, model: UInt32)? {
            let opened = devicePtr?.pointee.descriptor.map { (family: dc_descriptor_get_type($0), model: dc_descriptor_get_model($0)) }
            guard detectedModel != 0, detectedFamily != DC_FAMILY_NULL else { return opened ?? configuredParseTarget() }
            if descriptorCheck?.family != detectedFamily || descriptorCheck?.model != detectedModel {
                descriptorCheck = (detectedFamily, detectedModel,
                                   DeviceConfiguration.hasDescriptor(family: detectedFamily, model: detectedModel))
            }
            if descriptorCheck?.known == true { return (detectedFamily, detectedModel) }
            return opened ?? (detectedFamily, detectedModel)
        }

        /// What the host stored or the name implies, for a device opened without a descriptor.
        private func configuredParseTarget() -> (family: dc_family_t, model: UInt32)? {
            if let stored = deviceStorage.getStoredDevice(uuid: deviceUUID) { return (stored.family.asDCFamily, stored.model) }
            return DeviceConfiguration.fromName(deviceName).map { ($0.family.asDCFamily, $0.model) }
        }

        var deviceClock: GenericParser.DeviceClock? {
            guard let devicePtr, devicePtr.pointee.have_clock != 0 else { return nil }
            return GenericParser.DeviceClock(devtime: devicePtr.pointee.clock.devtime, systime: devicePtr.pointee.clock.systime)
        }
    }

    typealias ParseHook = (_ fingerprint: Data, _ parse: () throws -> DiveData) throws -> DiveData

    /// Whose contract a download follows.
    enum RetrievalPolicy {
        /// The `CBPeripheral` download's: it saves the fingerprint itself and completes with a `Bool`.
        case legacy
        /// `retrieveDiveLogs(session:)`'s: the host acknowledges the fingerprint, and the outcome is a `DiveDownloadResult`.
        case session
    }

    /// A parsed record with no profile samples AND no meaningful duration is
    /// an empty read, not a real dive. Both conditions are required so a
    /// genuine ultra-short dive -- which still carries samples -- is never
    /// dropped. See `CallbackContext.emptyReadCount`.
    static func isEmptyRead(_ dive: DiveData) -> Bool {
        dive.profile.isEmpty && dive.divetime <= 1
    }

    /// What a finished `dc_device_foreach` means for the caller and for the
    /// stored fingerprint.
    struct DownloadOutcome: Equatable {
        var succeeded: Bool
        var saveFingerprint: Bool
        /// Some dives arrived, then the download failed: the rest are still on
        /// the device and a later sync must fetch them.
        var interrupted: Bool
        var emptyReadOnly: Bool
        /// The download went through, but the parser rejected dives, so it failed.
        var parseRejected: Bool
    }

    /// Fingerprint rule: the stored fingerprint only advances when the whole
    /// enumeration succeeded. Drivers walk newest-first, so on any error the
    /// dives that did arrive are all newer than the failed one; storing any of
    /// their fingerprints would make the next sync stop before the gap. On
    /// error the old fingerprint is kept and the next sync re-walks from it
    /// (re-delivering the dives this session already got; hosts dedupe them).
    static func outcome(status: dc_status_t, family: dc_family_t, fingerprintMatched: Bool,
                        hasNewDives: Bool, hadStoredFingerprint: Bool, emptyReadCount: Int,
                        rejectedCount: Int = 0, unreadableCount: Int = 0) -> DownloadOutcome {
        var succeeded: Bool
        var saveFingerprint = false

        switch status {
        case DC_STATUS_SUCCESS:
            succeeded = true
            // A dive given up as unreadable no longer holds the fingerprint, even when no other dive came.
            saveFingerprint = hasNewDives || unreadableCount > 0
        case DC_STATUS_PROTOCOL where fingerprintMatched:
            succeeded = true
        case DC_STATUS_PROTOCOL where !hasNewDives && hadStoredFingerprint
            && family != DC_FAMILY_SUUNTO_NAUTIC && family != DC_FAMILY_CRESSI_DAVINCI:
            // Legacy leniency for drivers that end a no-new-dives walk with
            // PROTOCOL. A refused Nautic stream or invalid Da Vinci reply
            // is a real error even if the previous download had a fingerprint.
            succeeded = true
        default:
            succeeded = false
        }

        // An empty read never advances the fingerprint, so a clean retry
        // re-downloads; all-empty is a soft failure (e.g. "close the Suunto app").
        let emptyReadOnly = emptyReadCount > 0 && !hasNewDives && rejectedCount == 0
        if emptyReadCount > 0 {
            saveFingerprint = false
            if emptyReadOnly { succeeded = false }
        }

        // A dive rejected for the first time is one the download failed to deliver: the fingerprint stays before it.
        let parseRejected = rejectedCount > 0 && succeeded
        if rejectedCount > 0 {
            saveFingerprint = false
            succeeded = false
        }

        return DownloadOutcome(succeeded: succeeded, saveFingerprint: saveFingerprint,
                               interrupted: !succeeded && hasNewDives, emptyReadOnly: emptyReadOnly,
                               parseRejected: parseRejected)
    }

    static func outcome(status: dc_status_t, family: dc_family_t, context: CallbackContext,
                        previouslyRejected: Set<Data> = []) -> DownloadOutcome {
        let rejections = splitRejections(context.rejectedFingerprints, previouslyRejected: previouslyRejected)
        return outcome(status: status, family: family, fingerprintMatched: context.fingerprintMatched,
                       hasNewDives: context.hasNewDives, hadStoredFingerprint: context.hadStoredFingerprint,
                       emptyReadCount: context.emptyReadCount, rejectedCount: rejections.retry.count,
                       unreadableCount: rejections.unreadable.count)
    }

    /// A first rejection holds the fingerprint, so the next download tries the dive once more. The parser gives the
    /// same bytes the same answer, so a dive an earlier download rejected too is unreadable: holding it would re-walk
    /// every dive since the stored fingerprint on every sync and fail each one. A dive with no fingerprint can't be
    /// recognised again, so it always holds.
    static func splitRejections(_ rejected: [Data], previouslyRejected: Set<Data>) -> (retry: [Data], unreadable: [Data]) {
        var retry: [Data] = [], unreadable: [Data] = []
        for fingerprint in rejected {
            if !fingerprint.isEmpty && previouslyRejected.contains(fingerprint) {
                unreadable.append(fingerprint)
            } else {
                retry.append(fingerprint)
            }
        }
        return (retry, unreadable)
    }

    /// Unreadable dives stay remembered, so a download that ignores the fingerprint doesn't hold on them again.
    static func rememberedRejections(previous: Set<Data>, rejected: [Data], delivered: [Data]) -> Set<Data> {
        previous.union(rejected.filter { !$0.isEmpty }).subtracting(delivered)
    }

    /// The key the device's fingerprint is stored under: the stored device's model name, else libdivecomputer's.
    static func fingerprintDeviceType(_ context: CallbackContext) -> String {
        if let stored = context.deviceStorage.getStoredDevice(uuid: context.deviceUUID),
           let modelInfo = DeviceConfiguration.supportedModels.first(where: { $0.modelID == stored.model && $0.family == stored.family }) {
            return modelInfo.name
        }
        return context.deviceTypeFromLibDC ?? context.deviceName
    }

    /// Judges a finished download against the dives earlier downloads rejected and remembers this one's rejections.
    /// Returns the dives given up as unreadable. Main thread.
    static func settle(status: dc_status_t, family: dc_family_t, context: CallbackContext,
                       storage: DeviceFingerprintStorage = .shared) -> (outcome: DownloadOutcome, unreadable: [Data]) {
        guard let memory = rejectionMemory(context, storage: storage) else {
            return (outcome(status: status, family: family, context: context), [])
        }
        let previous = memory.read()
        let remembered = rememberedRejections(previous: previous, rejected: context.rejectedFingerprints,
                                              delivered: context.deliveredFingerprints)
        if remembered != previous {
            memory.write(remembered)
        }
        let unreadable = splitRejections(context.rejectedFingerprints, previouslyRejected: previous).unreadable
        return (outcome(status: status, family: family, context: context, previouslyRejected: previous), unreadable)
    }

    /// A session keys rejections by identity, the `CBPeripheral` download by device type and serial; the store keeps both in step.
    private static func rejectionMemory(_ context: CallbackContext, storage: DeviceFingerprintStorage)
        -> (read: () -> Set<Data>, write: (Set<Data>) -> Void)? {
        if context.policy == .session {
            let standIn = context.session?.fingerprintStandIn
            guard let identity = context.identity ?? context.session?.identity,
                  identity.storageKey(standIn: standIn) != nil else { return nil }
            return ({ storage.rejectedDives(for: identity, standIn: standIn) },
                    { storage.setRejectedDives($0, for: identity, standIn: standIn) })
        }
        guard let serial = context.deviceSerial else { return nil }
        let deviceType = fingerprintDeviceType(context)
        return ({ storage.rejectedDives(forDeviceType: deviceType, serial: serial) },
                { storage.setRejectedDives($0, forDeviceType: deviceType, serial: serial) })
    }

    /// The status a parse failure carries; DATAFORMAT when it carries none.
    static func parseFailureStatus(_ error: Error) -> dc_status_t {
        guard let error = error as? GenericParser.ParserError else { return DC_STATUS_DATAFORMAT }
        switch error {
        case .parserCreationFailed(let status), .datetimeRetrievalFailed(let status),
             .fieldRetrievalFailed(let status), .sampleProcessingFailed(let status):
            return status == DC_STATUS_SUCCESS ? DC_STATUS_DATAFORMAT : status
        case .invalidParameters:
            return DC_STATUS_DATAFORMAT
        }
    }

    /// A Suunto Nautic/Ocean entry the parser found isn't a dive (a run on an Ocean): its samples are UNSUPPORTED, which
    /// that parser returns for nothing else. Another family's UNSUPPORTED, or one from creating the parser or reading the
    /// date, is still a rejection.
    static func isNonDiveActivity(_ error: Error, family: dc_family_t) -> Bool {
        guard family == DC_FAMILY_SUUNTO_NAUTIC, let error = error as? GenericParser.ParserError,
              case .sampleProcessingFailed(let status) = error else { return false }
        return status == DC_STATUS_UNSUPPORTED
    }

    /// CANCELLED whatever the driver said, so a cut-short download never advances the fingerprint past dives left on the device.
    static func downloadStatus(foreach status: dc_status_t, closedMidDownload: Bool,
                               stoppedByHost: Bool) -> dc_status_t {
        closedMidDownload || stoppedByHost ? DC_STATUS_CANCELLED : status
    }

    /// The local wall clock at `now`; `timezone` is in seconds east of UTC, as `dc_datetime_mktime` and the drivers read it.
    static func clockSyncDateTime(at now: Date, in timeZone: TimeZone = .current) -> dc_datetime_t? {
        let comps = Calendar(identifier: .gregorian).dateComponents(in: timeZone, from: now)
        guard let year = comps.year, let month = comps.month, let day = comps.day,
              let hour = comps.hour, let minute = comps.minute, let second = comps.second else { return nil }
        var dt = dc_datetime_t()
        dt.year     = Int32(year)
        dt.month    = Int32(month)
        dt.day      = Int32(day)
        dt.hour     = Int32(hour)
        dt.minute   = Int32(minute)
        dt.second   = Int32(second)
        dt.timezone = Int32(timeZone.secondsFromGMT(for: now))
        return dt
    }

    /// Stable, human-stable name for a libdivecomputer status code, used for
    /// logging and for `DiveDataViewModel.lastDownloadStatus` (analytics).
    /// `DiveDataViewModel.lastDownloadStatus` after a Suunto Nautic/Ocean download stepped aside for another app.
    public static let otherAppActiveStatus = "otherAppActive"
    static let otherAppActiveMessage = "The Suunto app started using the watch, so the download stepped aside. Try again once it's done; what arrived is kept."

    static func statusName(_ status: dc_status_t) -> String {
        switch status {
        case DC_STATUS_SUCCESS:     return "SUCCESS"
        case DC_STATUS_DONE:        return "DONE"
        case DC_STATUS_UNSUPPORTED: return "UNSUPPORTED"
        case DC_STATUS_INVALIDARGS: return "INVALIDARGS"
        case DC_STATUS_NOMEMORY:    return "NOMEMORY"
        case DC_STATUS_NODEVICE:    return "NODEVICE"
        case DC_STATUS_NOACCESS:    return "NOACCESS"
        case DC_STATUS_IO:          return "IO"
        case DC_STATUS_TIMEOUT:     return "TIMEOUT"
        case DC_STATUS_PROTOCOL:    return "PROTOCOL"
        case DC_STATUS_DATAFORMAT:  return "DATAFORMAT"
        case DC_STATUS_CANCELLED:   return "CANCELLED"
        default:                    return "UNKNOWN(\(status))"
        }
    }

    static let diveCallbackClosure: @convention(c) (
        UnsafePointer<UInt8>?,
        UInt32,
        UnsafePointer<UInt8>?,
        UInt32,
        UnsafeMutableRawPointer?
    ) -> Int32 = { data, size, fingerprint, fsize, userdata in
        guard let data = data,
              let userdata = userdata else {
            return 0
        }
        
        let context = Unmanaged<CallbackContext>.fromOpaque(userdata).takeUnretainedValue()
        // Suunto Solution passes no fingerprint; a session still downloads those dives, it just can't commit one.
        guard fingerprint != nil || context.policy == .session else {
            return 0
        }
        
        if context.isCancelled() {
            logInfo("🛑 Download cancelled")
            context.stoppedByHost = true
            return 0
        }
        
        // 1. Capture Device Info (Once)
        if !context.hasDeviceInfo,
           let devicePtr = context.devicePtr,
           devicePtr.pointee.have_devinfo != 0 {
            context.deviceSerial = String(format: "%08x", devicePtr.pointee.devinfo.serial)
            context.detectedModel = devicePtr.pointee.devinfo.model
            
            // Capture the exact device type string from libdivecomputer
            if let modelCStr = devicePtr.pointee.model {
                context.deviceTypeFromLibDC = String(cString: modelCStr)
            }
            
            if let desc = devicePtr.pointee.descriptor {
                context.detectedFamily = dc_descriptor_get_type(desc)
            }
            context.identity = context.session?.refreshIdentity()

            // Update stored device with serial for fingerprint cleanup when forgetting
            if let session = context.session {
                // A reported 0 is no serial: stored, it would match every unit of the family.
                if let serial = context.identity?.serial {
                    session.deviceStorage.updateDeviceSerial(uuid: context.deviceUUID, serial: serial)
                }
            } else if let serial = context.deviceSerial {
                context.deviceStorage.updateDeviceSerial(uuid: context.deviceUUID, serial: serial)
            }

            // Firmware version reported alongside serial; a provenance snapshot
            // for the reading. 0 means the device reported none.
            let firmwareValue = devicePtr.pointee.devinfo.firmware
            if firmwareValue != 0 {
                context.deviceStorage.updateDeviceFirmware(uuid: context.deviceUUID, firmware: String(firmwareValue))
            }

            // Now that we have device info, load the stored fingerprint if we don't have it yet
            if context.useFingerprint, context.storedFingerprint == nil, let session = context.session {
                if let identity = context.identity {
                    context.storedFingerprint = context.viewModel.getFingerprint(for: identity, standIn: session.fingerprintStandIn)
                }
            } else if context.useFingerprint,
               context.storedFingerprint == nil,
               let deviceType = context.deviceTypeFromLibDC,
               let serial = context.deviceSerial {
                context.storedFingerprint = context.viewModel.getFingerprint(forDeviceType: deviceType, serial: serial)
            }

            // Update storage if hardware tells us something different (e.g. 13 vs 9)
            if context.policy == .session {
                DeviceConfiguration.updateDeviceConfigurationFromHardware(
                    deviceAddress: context.deviceUUID,
                    deviceDataPtr: devicePtr,
                    deviceName: context.deviceName,
                    storage: context.deviceStorage,
                    requireKnownModel: true,
                    transport: context.session?.identityTransport,
                    locator: context.session?.locator
                )
            } else {
                DeviceConfiguration.updateDeviceConfigurationFromHardware(
                    deviceAddress: context.deviceUUID,
                    deviceDataPtr: devicePtr,
                    deviceName: context.deviceName
                )
            }
            
            context.hasDeviceInfo = true
        }
        
        let fingerprintData = fingerprint.map { Data(bytes: $0, count: Int(fsize)) } ?? Data()

        // Capture the FIRST dive's fingerprint (most recent dive on the device)
        // This is what we'll compare against on the next download
        // Not keyed on logCount: a rejected newest dive leaves it at 1.
        let newest = context.lastFingerprint == nil
        if newest {
            context.lastFingerprint = fingerprintData
        }
        
        // Check if this dive matches our stored fingerprint (already downloaded)
        if let storedFingerprint = context.storedFingerprint,
           !(context.policy == .session && fingerprintData.isEmpty) {
            if storedFingerprint == fingerprintData {
                logInfo("✨ Found matching fingerprint - all new dives downloaded")
                context.fingerprintMatched = true
                return 0  // Stop enumeration - we've reached already-downloaded dives
            }
        }
        
        // 4. Parse & Store Dive
        let diveData: DiveData
        // The device's context, so the parser's ERROR and WARNING lines reach the host's log sink.
        let parserContext = context.devicePtr?.pointee.context
        var parseFamily = DC_FAMILY_NULL
        do {
            if context.policy == .session {
                guard let target = context.sessionParseTarget() else {
                    logError("Unknown device configuration for dive #\(context.logCount)")
                    if context.rejectedFingerprints.isEmpty { context.rejectionStatus = DC_STATUS_UNSUPPORTED }
                    // Recorded fingerprintless so it always holds: a configuration fault must never commit past the dive.
                    context.rejectedFingerprints.append(Data())
                    return 1
                }
                parseFamily = target.family
                let parse = {
                    try GenericParser.parseDiveData(
                        dcFamily: target.family,
                        model: target.model,
                        diveNumber: context.logCount,
                        diveData: data,
                        dataSize: Int(size),
                        context: parserContext,
                        fingerprint: fingerprintData.isEmpty ? nil : fingerprintData,
                        fallbackDate: nauticFallbackDate(family: target.family, fingerprint: fingerprintData),
                        clock: context.deviceClock,
                        retainParserInput: context.retainParserInput
                    )
                }
                diveData = try context.parseHook.map { try $0(fingerprintData, parse) } ?? parse()
            } else {
                guard let parsed = try parseLegacy(context, data: data, size: size, fingerprint: fingerprintData,
                                                   parserContext: parserContext, family: &parseFamily) else {
                    return 0
                }
                diveData = parsed
            }
        } catch let error where isNonDiveActivity(error, family: parseFamily) {
            // Not a dive: not delivered and not a rejection, so it never holds, and never becomes the fingerprint.
            logInfo("Skipping \(entryName(fingerprintData, family: parseFamily)): not a dive")
            if newest { context.lastFingerprint = nil }
            context.nonDiveCount += 1
            return 1
        } catch {
            // Go on to the older dives; settle decides whether this one holds the fingerprint.
            logError("❌ Failed to parse dive #\(context.logCount) (\(entryName(fingerprintData, family: parseFamily))): \(error)")
            if context.rejectedFingerprints.isEmpty { context.rejectionStatus = parseFailureStatus(error) }
            context.rejectedFingerprints.append(fingerprintData)
            return 1
        }

        // A record with no profile samples AND no duration isn't a real
        // dive -- it's an empty read. Skip it: don't surface a phantom
        // dive, don't count it as new, and (via emptyReadCount at
        // completion) don't advance the fingerprint. logCount still
        // advances so dive numbers stay unique. Both conditions are
        // required so a genuine ultra-short dive (which still carries
        // samples) is never dropped.
        if isEmptyRead(diveData) {
            logWarning("⚠️ Skipping empty/degenerate dive #\(context.logCount) (no samples, 0 duration)")
            context.emptyReadCount += 1
            context.logCount += 1
            return 1
        }

        // One main-queue turn per dive, enqueued before the finish block, so completion sees every dive.
        DispatchQueue.main.async {
            context.viewModel.appendDownloadedDive(diveData)
        }

        context.hasNewDives = true
        context.deliveredFingerprints.append(fingerprintData)
        context.logCount += 1
        return 1
    }

    /// Model selection for the `CBPeripheral` download; nil stops the walk (no configuration or family).
    private static func parseLegacy(_ context: CallbackContext, data: UnsafePointer<UInt8>, size: UInt32, fingerprint fingerprintData: Data,
                                    parserContext: OpaquePointer?, family parseFamily: inout dc_family_t) throws -> DiveData? {
        var familyToUse: dc_family_t
        var modelToUse: UInt32
        
        // PRIORITY ORDER FOR MODEL SELECTION:
        // 1. Hardware Detection (Most reliable if available)
        // 2. Stored/Forced Configuration (What the user selected)
        // 3. Name-based Detection (Fallback)
        
        // Without a descriptor there's no family to read a reported model under, so it goes by the stored one.
        if context.detectedModel != 0, context.detectedFamily != DC_FAMILY_NULL {
            familyToUse = context.detectedFamily
            modelToUse = context.detectedModel
        } else if let stored = context.deviceStorage.getStoredDevice(uuid: context.deviceUUID) {
            familyToUse = stored.family.asDCFamily
            modelToUse = stored.model
        } else if let deviceInfo = DeviceConfiguration.fromName(context.deviceName) {
            familyToUse = deviceInfo.family.asDCFamily
            modelToUse = deviceInfo.model
        } else {
            logError("❌ Unknown device configuration")
            return nil
        }

        guard let deviceFamily = DeviceConfiguration.DeviceFamily(dcFamily: familyToUse) else {
            logError("❌ Failed to map C family ID \(familyToUse) to Swift DeviceFamily enum")
            return nil
        }

        parseFamily = familyToUse
        return try GenericParser.parseDiveData(
            family: deviceFamily,
            model: modelToUse,
            diveNumber: context.logCount,
            diveData: data,
            dataSize: Int(size),
            context: parserContext,
            fingerprint: fingerprintData,
            fallbackDate: nauticFallbackDate(family: familyToUse, fingerprint: fingerprintData)
        )
    }

    /// A Suunto Nautic dive the parser finds no start in carries no datetime
    /// in the parsed stream, but the fingerprint IS the dive's start time (a
    /// little-endian UNIX timestamp). Supply it as a fallback so the dive
    /// parses instead of throwing on the missing datetime.
    private static func nauticFallbackDate(family: dc_family_t, fingerprint fingerprintData: Data) -> Date? {
        nauticID(family: family, fingerprint: fingerprintData).map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    /// A Suunto Nautic/Ocean fingerprint is the dive's logbook id, little-endian.
    private static func nauticID(family: dc_family_t, fingerprint: Data) -> UInt32? {
        guard family == DC_FAMILY_SUUNTO_NAUTIC, fingerprint.count == 4 else { return nil }
        let b = [UInt8](fingerprint)
        return UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
    }

    /// How a log line names a dive: a Nautic's logbook id, as the driver's own lines do, or else its fingerprint.
    static func entryName(_ fingerprint: Data, family: dc_family_t) -> String {
        if let id = nauticID(family: family, fingerprint: fingerprint) { return "entry \(id)" }
        return fingerprint.isEmpty ? "no fingerprint" : "fingerprint \(fingerprint.hexString)"
    }
    
    private static let fingerprintLookup: @convention(c) (
        UnsafeMutableRawPointer?, 
        UnsafePointer<CChar>?, 
        UnsafePointer<CChar>?, 
        UnsafeMutablePointer<Int>?
    ) -> UnsafeMutablePointer<UInt8>? = { context, deviceType, serial, size in
        guard let context = context, let size = size else {
            logWarning("⚠️ Fingerprint lookup called with nil context or size")
            return nil
        }
        
        let viewModel = Unmanaged<DiveDataViewModel>.fromOpaque(context).takeUnretainedValue()
        
        if let serialStr = serial.map({ String(cString: $0) }),
           let typeStr = deviceType.map({ String(cString: $0) }) {
             
             if let fingerprint = viewModel.getFingerprint(forDeviceType: typeStr, serial: serialStr) {
                size.pointee = fingerprint.count
                // Allocate with malloc, not Swift's allocator: close_device_data() on the C
                // side calls free() on this pointer, and mixing Swift's UnsafeMutablePointer
                // allocator with C free() is not a guaranteed-safe pairing.
                guard let raw = malloc(fingerprint.count) else { return nil }
                let buffer = raw.assumingMemoryBound(to: UInt8.self)
                fingerprint.copyBytes(to: buffer, count: fingerprint.count)
                return buffer
            } else {
                // No stored fingerprint -- return nil so the C bridge skips
                // dc_device_set_fingerprint entirely (configuredc.c checks
                // `fingerprint && fsize > 0` before calling it). Previously
                // this returned a 4-byte 0xFFFFFFFF sentinel, which broke
                // fingerprinting on any device whose fingerprint size isn't
                // 4 bytes (e.g. Oceanic/Aqualung Atom2 requires 8): passing
                // a wrongly-sized buffer makes dc_device_set_fingerprint
                // fail with DC_STATUS_INVALIDARGS, so fingerprinting never
                // took effect and every sync re-downloaded all dives.
                size.pointee = 0
                return nil
            }
        } else {
            logWarning("⚠️ Fingerprint lookup called with nil device type or serial")
        }
        return nil
    }

    /// A session's lookup: its context is the session, which keys the stored fingerprint by the computer's identity.
    private static let sessionFingerprintLookup: @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafePointer<CChar>?,
        UnsafePointer<CChar>?,
        UnsafeMutablePointer<Int>?
    ) -> UnsafeMutablePointer<UInt8>? = { context, _, _, size in
        guard let context, let size else { return nil }
        size.pointee = 0
        let session = Unmanaged<DiveComputerSession>.fromOpaque(context).takeUnretainedValue()
        // malloc, not Swift's allocator: the C side free()s it.
        guard let fingerprint = session.storedFingerprintForLookup(), !fingerprint.isEmpty,
              let raw = malloc(fingerprint.count) else { return nil }
        let buffer = raw.assumingMemoryBound(to: UInt8.self)
        fingerprint.copyBytes(to: buffer, count: fingerprint.count)
        size.pointee = fingerprint.count
        return buffer
    }
    
    private static var currentContext: CallbackContext?

    /// Test seam: the retrieval path with no live `CBPeripheral`/`CoreBluetoothManager`.
    static func retrieveDiveLogs(
            from devicePtr: UnsafeMutablePointer<device_data_t>,
            deviceName: String,
            deviceUUID: String,
            viewModel: DiveDataViewModel,
            isCancelled: @escaping () -> Bool,
            markFinished: @escaping () -> Void,
            closeCoordinator: RetrievalCloseCoordinator = RetrievalCloseCoordinator(),
            deviceStorage: DeviceStorage = .shared,
            syncClock: Bool = false,
            useFingerprint: Bool = true,
            onProgress: ((Int, Int) -> Void)? = nil,
            completion: @escaping (Bool) -> Void
        ) {
            runRetrieval(
                from: devicePtr,
                deviceName: deviceName,
                deviceUUID: deviceUUID,
                viewModel: viewModel,
                isCancelled: isCancelled,
                deviceStorage: deviceStorage,
                syncClock: syncClock,
                useFingerprint: useFingerprint,
                session: nil,
                parseHook: nil,
                closeCoordinator: closeCoordinator,
                onProgress: onProgress,
                noDevice: {
                    viewModel.setDetailedError("No device connection found", status: DC_STATUS_IO)
                    markFinished()
                    completion(false)
                },
                finish: { context, enumStatus, family in
                    finishLegacy(context, status: enumStatus, family: family, viewModel: viewModel,
                                 markFinished: markFinished, completion: completion)
                }
            )
        }

    /// Set `retainParserInput` to keep each successful dive’s input for local reprocessing. This copies the raw dive into memory.
    /// Saves no fingerprint itself: the result's `fingerprintCommit` (complete walks with no held dive; unreadable dives are skipped) waits for `acknowledge()`. Completes on main, with every dive in `viewModel.dives`, numbered.
    public static func retrieveDiveLogs(
            session: DiveComputerSession,
            viewModel: DiveDataViewModel,
            syncClock: Bool = false,
            useFingerprint: Bool = true,
            retainParserInput: Bool = false,
            nauticCheckpoint: NauticDownloadCheckpoint? = nil,
            onProgress: ((Int, Int) -> Void)? = nil,
            completion: @escaping (DiveDownloadResult) -> Void
        ) {
            retrieveDiveLogs(session: session, viewModel: viewModel, syncClock: syncClock, useFingerprint: useFingerprint,
                             retainParserInput: retainParserInput, nauticCheckpoint: nauticCheckpoint,
                             parseHook: nil, onProgress: onProgress, completion: completion)
        }

    static func retrieveDiveLogs(
            session: DiveComputerSession,
            viewModel: DiveDataViewModel,
            syncClock: Bool = false,
            useFingerprint: Bool = true,
            retainParserInput: Bool = false,
            nauticCheckpoint: NauticDownloadCheckpoint? = nil,
            parseHook: ParseHook?,
            onProgress: ((Int, Int) -> Void)? = nil,
            completion: @escaping (DiveDownloadResult) -> Void
        ) {
            func endEarly(_ outcome: DiveDownloadResult.Outcome, status: dc_status_t) {
                DispatchQueue.main.async {
                    if outcome == .cancelled {
                        viewModel.lastDownloadStatus = statusName(DC_STATUS_CANCELLED)
                        viewModel.updateProgress(.cancelled)
                    }
                    completion(DiveDownloadResult(outcome: outcome, status: status, divesDownloaded: 0,
                                                  parseFailureCount: 0, fingerprintCommit: nil))
                }
            }
            guard session.beginDownload() else {
                logWarning("Session for \(session.displayName) is closed or already downloading")
                return endEarly(.failed(DC_STATUS_INVALIDARGS), status: DC_STATUS_INVALIDARGS)
            }
            guard !session.isCancelled else {
                session.endDownload()
                return endEarly(.cancelled, status: DC_STATUS_CANCELLED)
            }
            runRetrieval(
                from: session.devicePtr,
                deviceName: session.displayName,
                deviceUUID: session.storageKey,
                viewModel: viewModel,
                // An owner's close held back by this download stops it between dives too.
                isCancelled: { session.isCancelled || session.closeCoordinator.isCloseDeferred(UnsafeMutableRawPointer(session.devicePtr)) },
                deviceStorage: session.deviceStorage,
                syncClock: syncClock,
                useFingerprint: useFingerprint,
                session: session,
                retainParserInput: retainParserInput,
                nauticCheckpoint: nauticCheckpoint,
                parseHook: parseHook,
                closeCoordinator: session.closeCoordinator,
                onProgress: onProgress,
                noDevice: {
                    viewModel.setDetailedError("No device connection found", status: DC_STATUS_IO)
                    session.endDownload()
                    completion(DiveDownloadResult(outcome: .failed(DC_STATUS_IO), status: DC_STATUS_IO, divesDownloaded: 0,
                                                  parseFailureCount: 0, fingerprintCommit: nil))
                },
                finish: { context, enumStatus, family in
                    let result = finishSession(context, status: enumStatus, family: family, viewModel: viewModel)
                    session.endDownload()
                    completion(result)
                }
            )
        }

    /// The download both overloads share; `noDevice` and `finish` run on the main thread.
    private static func runRetrieval(
            from devicePtr: UnsafeMutablePointer<device_data_t>,
            deviceName: String,
            deviceUUID: String,
            viewModel: DiveDataViewModel,
            isCancelled: @escaping () -> Bool,
            deviceStorage: DeviceStorage,
            syncClock: Bool,
            useFingerprint: Bool,
            session: DiveComputerSession?,
            retainParserInput: Bool = false,
            nauticCheckpoint: NauticDownloadCheckpoint? = nil,
            parseHook: ParseHook?,
            closeCoordinator: RetrievalCloseCoordinator,
            onProgress: ((Int, Int) -> Void)?,
            noDevice: @escaping () -> Void,
            finish: @escaping (CallbackContext, dc_status_t, dc_family_t) -> Void
        ) {
            let retrievalQueue = DispatchQueue(label: "com.libdcswift.retrieval", qos: .userInitiated)
            let policy: RetrievalPolicy = session == nil ? .legacy : .session
            // Before the hop, so a close from here on can't free the device under the queued download.
            closeCoordinator.begin(UnsafeMutableRawPointer(devicePtr))

            retrievalQueue.async {
                DispatchQueue.main.async { viewModel.applyResetProgress() }

                guard let dcDevice = devicePtr.pointee.device else {
                    DispatchQueue.main.async {
                        releaseDevice(devicePtr, closeCoordinator: closeCoordinator, session: session)
                        noDevice()
                    }
                    return
                }

                if dc_device_get_type(dcDevice) == DC_FAMILY_SUUNTO_NAUTIC {
                    let acknowledged = suunto_nautic_device_handshake_acknowledged(dcDevice) != 0
                    DispatchQueue.main.async { viewModel.lastHandshakeAcknowledged = acknowledged }
                }

                // Get device type from stored configuration (user-selected) for consistent fingerprint lookups
                let storedDevice = deviceStorage.getStoredDevice(uuid: deviceUUID)
                let deviceTypeForFingerprint: String
                if let stored = storedDevice,
                   let modelInfo = DeviceConfiguration.supportedModels.first(where: { $0.modelID == stored.model && $0.family == stored.family }) {
                    deviceTypeForFingerprint = modelInfo.name
                } else {
                    deviceTypeForFingerprint = DeviceConfiguration.getDeviceDisplayName(from: deviceName)
                }

                var storedFingerprint: Data? = nil
                // Set on the device before the walk, for a family that never sends DEVINFO and so never runs the C lookup.
                var devinfoLessFingerprint: Data?
                // Try to get fingerprint if we already have device info (from a previous connection)
                if devicePtr.pointee.have_devinfo != 0, let session {
                    if let identity = session.refreshIdentity() {
                        if let serial = identity.serial {
                            deviceStorage.updateDeviceSerial(uuid: deviceUUID, serial: serial)
                        }
                        if useFingerprint {
                            storedFingerprint = viewModel.getFingerprint(for: identity, standIn: session.fingerprintStandIn)
                        }
                    }
                } else if devicePtr.pointee.have_devinfo != 0 {
                    let serial = String(format: "%08x", devicePtr.pointee.devinfo.serial)
                    deviceStorage.updateDeviceSerial(uuid: deviceUUID, serial: serial)
                    if useFingerprint {
                        storedFingerprint = viewModel.getFingerprint(forDeviceType: deviceTypeForFingerprint, serial: serial)
                    }
                } else if let session, DiveComputerIdentity(descriptorOf: devicePtr, transport: session.identityTransport) != nil,
                          let identity = session.refreshIdentity() {
                    if useFingerprint {
                        storedFingerprint = viewModel.getFingerprint(for: identity, standIn: session.fingerprintStandIn)
                    }
                    devinfoLessFingerprint = storedFingerprint ?? Data()
                }

                let context = CallbackContext(
                    viewModel: viewModel,
                    deviceName: deviceName,
                    deviceUUID: deviceUUID,
                    storedFingerprint: storedFingerprint,
                    isCancelled: isCancelled,
                    deviceStorage: deviceStorage,
                    useFingerprint: useFingerprint,
                    policy: policy
                )
                context.retainParserInput = retainParserInput
                context.devicePtr = devicePtr
                context.parseHook = parseHook
                context.session = session
                context.identity = session?.identity
                
                let contextPtr = UnsafeMutableRawPointer(Unmanaged.passRetained(context).toOpaque())
                
                // Timer requires an active RunLoop on the current thread to fire, and
                // retrievalQueue is a plain DispatchQueue with no RunLoop pumping while
                // blocked in dc_device_foreach below, so Timer.scheduledTimer would never
                // fire here. DispatchSourceTimer works on any queue.
                let progressTimer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
                progressTimer.schedule(deadline: .now(), repeating: 0.25)
                progressTimer.setEventHandler {
                    if devicePtr.pointee.have_progress != 0 {
                        onProgress?(Int(devicePtr.pointee.progress.current), Int(devicePtr.pointee.progress.maximum))
                    }
                }
                let progressTimerStopped = DispatchSemaphore(value: 0)
                progressTimer.setCancelHandler { progressTimerStopped.signal() }
                progressTimer.resume()
                
                if useFingerprint {
                    if let session {
                        session.retainLookupContext(viewModel)
                        devicePtr.pointee.lookup_fingerprint = sessionFingerprintLookup
                    } else {
                        devicePtr.pointee.fingerprint_context = Unmanaged.passUnretained(viewModel).toOpaque()
                        devicePtr.pointee.lookup_fingerprint = fingerprintLookup
                    }
                } else {
                    session?.releaseLookupContext()
                    // An earlier download on this connection may have set one on the device.
                    devicePtr.pointee.fingerprint_context = nil
                    devicePtr.pointee.lookup_fingerprint = nil
                    dc_device_set_fingerprint(dcDevice, nil, 0)
                }
                if useFingerprint, let devinfoLessFingerprint {
                    let status = devinfoLessFingerprint.withUnsafeBytes {
                        dc_device_set_fingerprint(dcDevice, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count))
                    }
                    if status != DC_STATUS_SUCCESS {
                        logWarning("Couldn't set the stored fingerprint on \(deviceName): DC_STATUS_\(statusName(status))")
                    }
                }
                
                let foreachStatus: dc_status_t
                if let nauticCheckpoint {
                    foreachStatus = nauticCheckpoint.withBuffer(on: dcDevice, key: deviceUUID) {
                        dc_device_foreach(dcDevice, diveCallbackClosure, contextPtr)
                    }
                } else {
                    foreachStatus = dc_device_foreach(dcDevice, diveCallbackClosure, contextPtr)
                }
                var driverNonDives: UInt32 = 0
                if dc_device_get_type(dcDevice) == DC_FAMILY_SUUNTO_NAUTIC,
                   suunto_nautic_device_get_nondives(dcDevice, &driverNonDives) == DC_STATUS_SUCCESS {
                    context.nonDiveCount += Int(driverNonDives)
                }
                let closedMidDownload = closeCoordinator.isCloseDeferred(UnsafeMutableRawPointer(devicePtr))
                if closedMidDownload {
                    logWarning("Download stopped because the device is being closed")
                }
                let enumStatus = downloadStatus(foreach: foreachStatus, closedMidDownload: closedMidDownload,
                                                stoppedByHost: context.stoppedByHost)
                if policy == .session, useFingerprint, devicePtr.pointee.fingerprint != nil, devicePtr.pointee.fsize > 0 {
                    context.deviceHadStoredFingerprint = true
                }
                if enumStatus == DC_STATUS_IO, dc_device_get_type(dcDevice) == DC_FAMILY_SUUNTO_NAUTIC,
                   suunto_nautic_device_taken_over(dcDevice) != 0 {
                    context.otherAppActive = true
                    logWarning("Another app (the Suunto app) started using \(deviceName); the download stepped aside. Try again once it is done.")
                }

                // Log errors for debugging
                if enumStatus != DC_STATUS_SUCCESS && enumStatus != DC_STATUS_PROTOCOL {
                    logError("❌ Download failed: DC_STATUS_\(statusName(enumStatus))")
                }

                progressTimer.cancel()
                // The handler reads devicePtr, which a held-back close frees.
                progressTimerStopped.wait()

                // Sync the device clock to system time while the BLE session is still open.
                // Runs after a normal successful download, and also on the "no new dives"
                // fingerprint-match path so routine check-ins still update the clock.
                // DC_STATUS_UNSUPPORTED is normal for devices without timesync support.
                let clockSyncAllowed = enumStatus == DC_STATUS_SUCCESS
                    || (enumStatus == DC_STATUS_PROTOCOL && context.fingerprintMatched)
                if syncClock && clockSyncAllowed {
                    if var dt = clockSyncDateTime(at: Date()) {
                        let clockStatus = dc_device_timesync(dcDevice, &dt)
                        switch clockStatus {
                        case DC_STATUS_SUCCESS:
                            logInfo("✅ Device clock synced to system time")
                        case DC_STATUS_UNSUPPORTED:
                            logInfo("ℹ️ This device does not support clock synchronization")
                        default:
                            logWarning("⚠️ Clock sync failed with status: \(clockStatus)")
                        }
                    } else {
                        logWarning("⚠️ Clock sync skipped: could not extract date components")
                    }
                }

                let family = dc_device_get_type(dcDevice)
                DispatchQueue.main.async {
                    // Before completion, so the host never sees a device a held-back close is about to free.
                    releaseDevice(devicePtr, closeCoordinator: closeCoordinator, session: session)
                    finish(context, enumStatus, family)
                    context.isCompleted = true
                    Unmanaged<CallbackContext>.fromOpaque(contextPtr).release()
                }

                // A session's view model must not outlive its close through this static.
                if policy == .legacy {
                    currentContext = context
                }
            }
        }

    /// Ends the download's hold on the device and runs a close it held back; an adopted session lets go of the device first.
    private static func releaseDevice(_ devicePtr: UnsafeMutablePointer<device_data_t>,
                                      closeCoordinator: RetrievalCloseCoordinator, session: DiveComputerSession?) {
        guard let heldClose = closeCoordinator.end(UnsafeMutableRawPointer(devicePtr)) else { return }
        session?.ownerWillCloseDevice()
        heldClose()
    }

    private static func finishLegacy(_ context: CallbackContext, status enumStatus: dc_status_t, family: dc_family_t,
                                     viewModel: DiveDataViewModel, markFinished: () -> Void, completion: (Bool) -> Void) {
        let (outcome, unreadable) = settle(status: enumStatus, family: family, context: context)
        let failureStatus = outcome.parseRejected ? context.rejectionStatus : enumStatus
        let downloadSucceeded = outcome.succeeded
        let shouldSaveFingerprint = outcome.saveFingerprint
        let emptyReadOnly = outcome.emptyReadOnly
        markFinished()

        // Record a stable status key for analytics before routing.
        viewModel.lastDownloadStatus = emptyReadOnly
            ? "emptyRead"
            : (downloadSucceeded ? "success" : statusName(failureStatus))
        viewModel.lastDownloadInterruption = outcome.interrupted
            ? DiveDataViewModel.DownloadInterruption(status: statusName(failureStatus),
                                                     divesDownloaded: context.logCount - 1 - context.emptyReadCount,
                                                     divesRejected: context.rejectedCount)
            : nil
        viewModel.lastUnreadableDives = downloadSucceeded ? unreadable : []
        viewModel.lastNonDivesSkipped = context.nonDiveCount
        logNonDives(context.nonDiveCount)

        // Handle the outcome
        if !downloadSucceeded {
            if context.stoppedByHost {
                logInfo("Download stopped by the app after \(context.logCount - 1) dive(s); fingerprint kept")
                viewModel.updateProgress(.cancelled)
            } else if context.otherAppActive {
                logWarning("Download stepped aside for another app after \(context.logCount - 1) dive(s); fingerprint kept")
                viewModel.lastDownloadStatus = otherAppActiveStatus
                viewModel.setDetailedError(otherAppActiveMessage, status: enumStatus)
            } else if emptyReadOnly {
                logWarning("⚠️ Download returned only empty reads (\(context.emptyReadCount)) — likely BLE contention (official app holding the link)")
                viewModel.updateProgress(.emptyRead)
            } else if outcome.parseRejected {
                logWarning("⚠️ \(context.rejectedCount) dive(s) failed to parse: DC_STATUS_\(statusName(failureStatus)); fingerprint kept")
                viewModel.setDetailedError("\(context.rejectedCount) dive(s) couldn't be read. Sync again to try once more; a dive that still can't be read is then skipped.", status: failureStatus)
            } else if outcome.interrupted {
                logWarning("⚠️ Download interrupted after \(context.logCount - 1) dive(s): DC_STATUS_\(statusName(enumStatus)); fingerprint kept")
                viewModel.setDetailedError("Some dives couldn't be downloaded. Reconnect and sync again to fetch the rest.", status: enumStatus)
            } else {
                viewModel.setDetailedError("Download incomplete - DC_STATUS error code: \(enumStatus)", status: enumStatus)
            }
            completion(false)
        } else {
            // Download completed successfully
            if !unreadable.isEmpty {
                logWarning("⚠️ \(unreadable.count) dive(s) failed to parse again; skipped as unreadable, the fingerprint moves past them")
            }
            if shouldSaveFingerprint, let lastFP = context.lastFingerprint, let serial = context.deviceSerial {
                // Use stored device configuration (user-selected) for consistent fingerprint storage
                let deviceType = fingerprintDeviceType(context)
                logInfo("✅ Download completed - \(context.logCount - 1) dive(s) downloaded")
                viewModel.saveFingerprint(lastFP, deviceType: deviceType, serial: serial)
                viewModel.finalizeDiveNumbering()  // Sort by date and renumber (oldest = #1)
                viewModel.updateProgress(.completed)
            } else if context.fingerprintMatched || (context.storedFingerprint != nil && !context.hasNewDives) {
                logInfo("ℹ️ No new dives found")
                viewModel.updateProgress(.noNewDives)
            } else {
                viewModel.finalizeDiveNumbering()  // Sort by date and renumber (oldest = #1)
                viewModel.updateProgress(.completed)
            }
            completion(true)
        }
    }

    /// `outcome`'s rule, with a commit in place of the save: a cancel, a failure or a first parse rejection never commits.
    static func sessionOutcome(_ outcome: DownloadOutcome, status: dc_status_t, heldCount: Int, rejectionStatus: dc_status_t,
                               fingerprintMatched: Bool, hadStoredFingerprint: Bool, hasNewDives: Bool,
                               otherAppActive: Bool = false)
        -> (outcome: DiveDownloadResult.Outcome, commits: Bool) {
        if status == DC_STATUS_CANCELLED { return (.cancelled, false) }
        if otherAppActive { return (.otherAppActive, false) }
        guard outcome.succeeded else {
            if outcome.emptyReadOnly { return (.emptyRead, false) }
            if outcome.parseRejected { return (.parseRejected(count: heldCount, status: rejectionStatus), false) }
            return (outcome.interrupted ? .interrupted(status) : .failed(status), false)
        }
        if outcome.saveFingerprint { return (.completed, true) }
        if fingerprintMatched || (hadStoredFingerprint && !hasNewDives) { return (.noNewDives, false) }
        return (.completed, false)
    }

    private static func finishSession(_ context: CallbackContext, status enumStatus: dc_status_t, family: dc_family_t,
                                      viewModel: DiveDataViewModel) -> DiveDownloadResult {
        let (settled, unreadable) = settle(status: enumStatus, family: family, context: context,
                                           storage: viewModel.fingerprintStore)
        let (outcome, commits) = sessionOutcome(settled, status: enumStatus,
                                                heldCount: context.rejectedCount - unreadable.count,
                                                rejectionStatus: context.rejectionStatus,
                                                fingerprintMatched: context.fingerprintMatched,
                                                hadStoredFingerprint: context.hadStoredFingerprint,
                                                hasNewDives: context.hasNewDives,
                                                otherAppActive: context.otherAppActive)
        let divesDownloaded = context.logCount - 1 - context.emptyReadCount
        let skipped = settled.succeeded ? unreadable : []

        var commit: FingerprintCommit?
        let identity = context.identity ?? context.session?.identity
        let standIn = context.session?.fingerprintStandIn
        // No fingerprints (Suunto Solution), or no serial and no stand-in to key one by: every download fetches every dive.
        if commits, let lastFP = context.lastFingerprint, !lastFP.isEmpty, let identity,
           identity.storageKey(standIn: standIn) != nil {
            commit = FingerprintCommit(fingerprint: lastFP, identity: identity, standIn: standIn, viewModel: viewModel)
        }

        let failureStatus = settled.parseRejected ? context.rejectionStatus : enumStatus
        viewModel.lastDownloadInterruption = settled.interrupted
            ? DiveDataViewModel.DownloadInterruption(status: statusName(failureStatus), divesDownloaded: divesDownloaded,
                                                     divesRejected: context.rejectedCount)
            : nil
        viewModel.lastUnreadableDives = skipped
        viewModel.lastNonDivesSkipped = context.nonDiveCount
        logNonDives(context.nonDiveCount)
        if context.hasNewDives {
            viewModel.applyDiveNumbering()  // Sort by date and renumber (oldest = #1) before completion reads them
        }
        if !skipped.isEmpty {
            logWarning("\(skipped.count) dive(s) failed to parse again; skipped as unreadable, the commit moves past them")
        }

        switch outcome {
        case .completed:
            logInfo("Download completed - \(divesDownloaded) dive(s) downloaded\(commit == nil ? "" : "; fingerprint awaits acknowledgement")")
            viewModel.lastDownloadStatus = "success"
            viewModel.updateProgress(.completed)
        case .noNewDives:
            logInfo("No new dives found")
            viewModel.lastDownloadStatus = "success"
            viewModel.updateProgress(.noNewDives)
        case .cancelled:
            logInfo("Download cancelled after \(divesDownloaded) dive(s); fingerprint kept")
            viewModel.lastDownloadStatus = statusName(DC_STATUS_CANCELLED)
            viewModel.updateProgress(.cancelled)
        case .emptyRead:
            logWarning("Download returned only empty reads (\(context.emptyReadCount)), likely BLE contention (official app holding the link)")
            viewModel.lastDownloadStatus = "emptyRead"
            viewModel.updateProgress(.emptyRead)
        case .parseRejected(let count, let status):
            logWarning("\(count) dive(s) failed to parse: DC_STATUS_\(statusName(status)); fingerprint kept")
            viewModel.lastDownloadStatus = statusName(status)
            viewModel.setDetailedError(parseRejectedMessage(rejected: count, downloaded: divesDownloaded), status: status)
        case .interrupted(let status):
            logWarning("Download interrupted after \(divesDownloaded) dive(s): DC_STATUS_\(statusName(status)); fingerprint kept")
            viewModel.lastDownloadStatus = statusName(status)
            viewModel.setDetailedError("Some dives couldn't be downloaded. Reconnect and sync again to fetch the rest.", status: status)
        case .otherAppActive:
            logWarning("Download stepped aside for another app after \(divesDownloaded) dive(s); fingerprint kept")
            viewModel.lastDownloadStatus = otherAppActiveStatus
            viewModel.setDetailedError(otherAppActiveMessage, status: enumStatus)
        case .failed(let status):
            viewModel.lastDownloadStatus = statusName(status)
            viewModel.setDetailedError("Download incomplete - DC_STATUS error code: \(status)", status: status)
        }

        return DiveDownloadResult(outcome: outcome, status: enumStatus, divesDownloaded: divesDownloaded,
                                  parseFailureCount: context.rejectedCount, unreadableDives: skipped,
                                  nonDivesSkipped: context.nonDiveCount, fingerprintCommit: commit, identity: identity)
    }

    private static func logNonDives(_ count: Int) {
        guard count > 0 else { return }
        logInfo("Skipped \(nonDivesSkippedText(count))")
    }

    /// "1 non-dive activity", "2 non-dive activities".
    public static func nonDivesSkippedText(_ count: Int) -> String {
        count == 1 ? "1 non-dive activity" : "\(count) non-dive activities"
    }

    /// The `CBPeripheral` download's words for a first rejection, plus what else arrived.
    static func parseRejectedMessage(rejected: Int, downloaded: Int) -> String {
        func dives(_ n: Int) -> String { n == 1 ? "1 dive" : "\(n) dives" }
        let failed = "\(dives(rejected)) couldn't be read. Sync again to try once more; a dive that still can't be read is then skipped."
        guard downloaded > 0 else { return failed }
        return failed + " \(downloaded) other \(downloaded == 1 ? "dive was" : "dives were") downloaded."
    }

    /// Legacy contract, kept for existing callers: saves the fingerprint itself instead of offering a commit; prefer `retrieveDiveLogs(session:)`.
    public static func retrieveDiveLogs(
            from devicePtr: UnsafeMutablePointer<device_data_t>,
            device: CBPeripheral,
            viewModel: DiveDataViewModel,
            bluetoothManager: CoreBluetoothManager,
            syncClock: Bool = false,
            useFingerprint: Bool = true,
            onProgress: ((Int, Int) -> Void)? = nil,
            completion: @escaping (Bool) -> Void
        ) {
            markRetrievalStarted(bluetoothManager)
            retrieveDiveLogs(
                from: devicePtr,
                deviceName: device.name ?? "Unknown Device",
                deviceUUID: device.identifier.uuidString,
                viewModel: viewModel,
                // Matches the pre-seam nil semantics: a deallocated manager reads as cancelled.
                isCancelled: { [weak bluetoothManager] in bluetoothManager?.isRetrievingLogs == false },
                markFinished: { markRetrievalFinished(bluetoothManager) },
                closeCoordinator: bluetoothManager.retrievalClose,
                deviceStorage: .shared,
                syncClock: syncClock,
                useFingerprint: useFingerprint,
                onProgress: onProgress,
                completion: completion
            )
        }

    public static func getCurrentContext() -> CallbackContext? {
        return currentContext
    }

    // Set on the caller's turn, not later on the retrieval queue, so a cancel issued right after the call isn't overwritten.
    static func markRetrievalStarted(_ holder: RetrievalFlagHolder) {
        if Thread.isMainThread {
            holder.isRetrievingLogs = true
        } else {
            DispatchQueue.main.sync { holder.isRetrievingLogs = true }
        }
    }

    // Runs before completion so a download started from the completion handler keeps its flag.
    static func markRetrievalFinished(_ holder: RetrievalFlagHolder) {
        holder.isRetrievingLogs = false
    }
}
