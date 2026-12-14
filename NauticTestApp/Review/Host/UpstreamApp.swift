import CoreBluetooth
import LibDCBridge
import LibDCSwift
import SwiftUI
import UpstreamNautic

private let revision = "66354154c1ff97c011753e0b36d4bf83c5789cec"

@main
struct UpstreamApp: App {
    var body: some Scene { WindowGroup { CaptureView() } }
}

private final class Capture {
    private let lock = NSLock()
    private var stopped = false
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private var link: UnsafeMutablePointer<ble_object_t>!
    private static func capture(_ ptr: UnsafeMutableRawPointer?) -> Capture {
        Unmanaged<Capture>.fromOpaque(ptr!).takeUnretainedValue()
    }

    func run(id: UUID, name: String, file: URL) -> String {
        let header = "DC Tester 1.0 (36), upstream PR 73 at \(revision)\nFull manual download, \(name), \(Date().ISO8601Format())\n"
        do { try header.write(to: file, atomically: true, encoding: .utf8) }
        catch { return "Could not create the capture file." }
        initializeBLEManager()
        link = createBLEObject()
        defer { freeBLEObject(link) }
        guard connectToBLEDevice(link, id.uuidString) else {
            let result = "Bluetooth connection failed before the upstream driver opened."
            if let h = try? FileHandle(forWritingTo: file) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data((result + "\n").utf8))
                try? h.close()
            }
            return result
        }
        defer { _ = ble_close(link) }
        var transport = NauticTransport(link: Unmanaged.passUnretained(self).toOpaque(),
            timeout: { p, ms in ble_set_timeout(Capture.capture(p).link, ms).rawValue },
            read: { p, b, n, actual in
                let run = Capture.capture(p)
                if run.isStopped { return DC_STATUS_CANCELLED.rawValue }
                return ble_read(run.link, b, n, actual).rawValue
            },
            write: { p, b, n, actual in
                let run = Capture.capture(p)
                if run.isStopped { return DC_STATUS_CANCELLED.rawValue }
                return ble_write(run.link, b, n, actual).rawValue
            },
            cancelled: { Capture.capture($0).isStopped })
        var entries: UInt32 = 0
        let status = NauticReviewDownload(&transport, name.localizedCaseInsensitiveContains("Ocean"), file.path, &entries)
        return status == 0 ? "Download finished. Received \(entries) logbook entries." : "Download ended with status \(status) after \(entries) entries. Please share the log."
    }
}

private struct CaptureView: View {
    @ObservedObject private var bluetooth = CoreBluetoothManager.sharedManager
    @State private var capture: Capture?
    @State private var message = ""
    @State private var file: URL?
    private var latestKey: String { "upstream73LastCapture" }

    var body: some View {
        NavigationStack {
            List {
                Section("Upstream PR #73 · 66354154") {
                    Text("Close the Suunto app on devices using this watch. Keep DC Tester open and tap your watch for one full download.")
                    Button(bluetooth.isScanning ? "Stop scanning" : "Scan for watches") {
                        if bluetooth.isScanning { bluetooth.stopScanning() }
                        else { bluetooth.startScanning(omitUnsupportedPeripherals: false) }
                    }.disabled(!bluetooth.isBluetoothReady || capture != nil)
                    ForEach(bluetooth.discoveredPeripherals, id: \.identifier) { peripheral in
                        let name = peripheral.name ?? ""
                        if name.localizedCaseInsensitiveContains("Nautic") || name.localizedCaseInsensitiveContains("Ocean") {
                            Button(name) { start(peripheral.identifier, name: name) }.disabled(capture != nil)
                        }
                    }
                }
                if !message.isEmpty { Text(message) }
                if let capture { Button("Cancel download") { capture.stop() } }
                if let file, capture == nil {
                    Section {
                        ShareLink("Share full log", item: file)
                    } footer: { Text("Send privately. The log can contain device identifiers and dive locations.") }
                }
            }
            .navigationTitle("DC Tester")
            .onAppear {
                if let path = UserDefaults.standard.string(forKey: latestKey),
                   FileManager.default.fileExists(atPath: path) { file = URL(fileURLWithPath: path) }
            }
        }
    }

    private func start(_ id: UUID, name: String) {
        guard capture == nil else { return }
        bluetooth.stopScanning()
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = folder.appendingPathComponent("DC-Tester-36-\(UUID().uuidString).txt")
        let job = Capture()
        capture = job
        file = nil
        UserDefaults.standard.set(url.path, forKey: latestKey)
        UIApplication.shared.isIdleTimerDisabled = true
        message = "Downloading from \(name)…"
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = job.run(id: id, name: name, file: url)
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = false
                message = outcome
                file = FileManager.default.fileExists(atPath: url.path) ? url : nil
                capture = nil
            }
        }
    }
}
