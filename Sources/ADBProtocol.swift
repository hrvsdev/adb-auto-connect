import Foundation
import Darwin
import Combine

struct ADBDevice: Identifiable, Equatable, Sendable {
    let serial: String
    let state: String
    let model: String?
    let product: String?
    let deviceCode: String?
    let transportId: String?
    var friendlyName: String?
    var resolvedEndpoint: String?

    var id: String { serial }

    var isWireless: Bool {
        serial.contains("_adb-tls-connect") || Self.looksLikeHostPort(serial)
    }

    var canStayDisconnected: Bool {
        Self.looksLikeHostPort(serial)
    }

    var isReady: Bool {
        state == "device"
    }

    var displayName: String {
        if let friendlyName, !friendlyName.isEmpty {
            return friendlyName
        }
        if let model, !model.isEmpty {
            return model.replacingOccurrences(of: "_", with: " ")
        }
        return "Android device"
    }

    var transportLabel: String {
        isWireless ? "Wi-Fi" : "USB"
    }

    var menuTitle: String {
        let base = "\(displayName) · \(transportLabel)"
        switch state {
        case "device":
            return base
        case "offline":
            return "\(base) · Offline"
        case "unauthorized":
            return "\(base) · Authorization required"
        default:
            return "\(base) · \(state.capitalized)"
        }
    }

    var mdnsInstanceName: String? {
        guard let range = serial.range(of: "._adb-tls-connect._tcp") else { return nil }
        return String(serial[..<range.lowerBound])
    }

    var endpointHost: String? {
        guard let ep = resolvedEndpoint else { return nil }
        return Self.extractHost(from: ep)
    }

    static func extractHost(from endpoint: String) -> String? {
        guard let lastColon = endpoint.lastIndex(of: ":") else { return nil }
        let host = String(endpoint[..<lastColon])
        return host.isEmpty ? nil : host
    }

    static func looksLikeHostPort(_ value: String) -> Bool {
        guard let lastColon = value.lastIndex(of: ":") else { return false }
        let host = value[..<lastColon]
        let portStr = value[value.index(after: lastColon)...]
        guard !host.isEmpty, let port = Int(portStr), (1...65535).contains(port) else {
            return false
        }
        return true
    }
}

struct MDNSService: Equatable, Sendable {
    let instance: String
    let serviceType: String
    let address: String
}

struct MDNSQueryError: Error, Sendable {
    let message: String
}

enum DaemonState: Equatable, Sendable {
    case starting
    case running
    case missingExecutable
    case error(String)
}

/// Holds only a reference to the active tracking FD so external callers can unblock `recv`
/// via `shutdown(SHUT_RDWR)` without ever double-closing the descriptor. The stream worker
/// owns `close(fd)` exclusively.
private final class SocketHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false

    func resetForNewRun() {
        lock.lock()
        cancelled = false
        lock.unlock()
    }

    func register(_ newFD: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {
            return false
        }
        fd = newFD
        return true
    }

    func unregister(expected expectedFD: Int32) {
        lock.lock()
        if fd == expectedFD {
            fd = -1
        }
        lock.unlock()
    }

    func shutdownActive(markCancelled: Bool) {
        lock.lock()
        if markCancelled {
            cancelled = true
        }
        let current = fd
        if current >= 0 {
            _ = Darwin.shutdown(current, SHUT_RDWR)
        }
        lock.unlock()
    }
}

/// Thread-safe handle allowing Swift Task cancellation to terminate a running child `Process`
/// without racing the `attach -> proc.run()` transition.
private final class CancellableProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ proc: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {
            return false
        }
        process = proc
        return true
    }

    /// Must be called immediately after `proc.run()` to close the race where `cancel()`
    /// arrived while the process was not yet running.
    func terminateIfCancelled() {
        lock.lock()
        let shouldKill = cancelled
        let proc = process
        lock.unlock()
        if shouldKill, let proc, proc.isRunning {
            proc.terminate()
        }
    }

    func detach() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

/// Drains a Pipe's read FileHandle asynchronously using non-blocking I/O + DispatchSourceRead,
/// allowing bounded-deadline cancellation even if a grandchild process keeps the write end open.
/// The DispatchSource's cancelHandler has sole ownership of closing the FileHandle so `finish`
/// can never close an FD while `drainAvailable()` is still running.
private final class NonBlockingPipeReader: @unchecked Sendable {
    private static let maxBytesPerDrain = 64 * 1024
    private static let maxTotalBytes = 2 * 1024 * 1024

    private let handle: FileHandle
    private var source: DispatchSourceRead?
    private let lock = NSLock()
    private var buffer = Data()
    private let done = DispatchSemaphore(value: 0)

    init(handle: FileHandle, queue: DispatchQueue) {
        self.handle = handle
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            try? handle.close()
            done.signal()
            return
        }

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        self.source = src

        src.setEventHandler { [weak self] in
            self?.drainAvailable(maxBytes: Self.maxBytesPerDrain)
        }
        // Strongly capture `self` until cancellation completes so `handle` stays alive
        // and is closed exclusively after GCD guarantees no more eventHandlers will run.
        src.setCancelHandler {
            self.drainAvailable(maxBytes: Self.maxBytesPerDrain)
            try? self.handle.close()
            self.done.signal()
        }
        src.resume()
    }

    private func drainAvailable(maxBytes: Int) {
        guard let source else { return }
        let fd = handle.fileDescriptor
        guard fd >= 0 else {
            source.cancel()
            return
        }
        var chunk = [UInt8](repeating: 0, count: 4096)
        var bytesThisDrain = 0

        while bytesThisDrain < maxBytes {
            lock.lock()
            let remainingTotal = Self.maxTotalBytes - buffer.count
            lock.unlock()
            if remainingTotal <= 0 {
                source.cancel()
                return
            }

            let toRead = min(chunk.count, min(maxBytes - bytesThisDrain, remainingTotal))
            let n = Darwin.read(fd, &chunk, toRead)
            if n > 0 {
                bytesThisDrain += n
                lock.lock()
                buffer.append(chunk, count: n)
                lock.unlock()
            } else if n == 0 {
                source.cancel()
                return
            } else {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                source.cancel()
                return
            }
        }
    }

    func finish(deadline: DispatchTime) -> Data {
        if done.wait(timeout: deadline) == .timedOut {
            source?.cancel()
            _ = done.wait(timeout: .now() + .milliseconds(100))
        }
        lock.lock()
        let result = buffer
        lock.unlock()
        return result
    }
}

@MainActor
final class ADBManager: ObservableObject {
    @Published var devices: [ADBDevice] = []
    @Published var daemonState: DaemonState = .starting
    @Published var certRejectedWarning: Bool = false

    nonisolated static let serverHost = "127.0.0.1"
    nonisolated static let serverPort: UInt16 = 5037
    nonisolated static let serverSocketArg = "tcp:localhost:5037"

    let adbPath: String
    private var serverProcess: Process?
    private var stderrPipe: Pipe?
    private var trackerTask: Task<Void, Never>?
    private var isStopping = false
    private var isReconnecting = false
    private var ownsServerProcess = false
    private let socketHolder = SocketHolder()

    // Track certificate rejections per wireless serial when identifiable so another device
    // connecting does not silently hide an affected phone's re-pair warning.
    private var rejectedWirelessSerials: Set<String> = []
    private var unattributedCertRejection: Bool = false
    private var awaitingRejectionSerial: Bool = false
    private var stderrByteBuffer = Data()

    // Direct ip:port addresses connected as reconnect fallbacks, reconciled against
    // subsequent mDNS snapshots so delayed mDNS auto-connect never leaves duplicates.
    private var pendingFallbackAddresses: Set<String> = []
    private var reconcilingDuplicates = false
    private var needsReconcileAgain = false

    // Cached per-connection metadata keyed by "<serial>#<transportId>"
    private var cachedNames: [String: String] = [:]
    private var cachedEndpoints: [String: String] = [:]
    private var inFlightMetadataKeys: Set<String> = []

    init() {
        let candidates = [
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
        ]
        self.adbPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            ?? (NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb")
    }

    var readyDevices: [ADBDevice] {
        devices.filter(\.isReady)
    }

    var connectedCount: Int {
        readyDevices.count
    }

    var wirelessConnectedCount: Int {
        readyDevices.filter(\.isWireless).count
    }

    var hasWirelessConnected: Bool {
        wirelessConnectedCount > 0
    }

    var hasUSBConnected: Bool {
        readyDevices.contains { !$0.isWireless }
    }

    func start() {
        isStopping = false
        socketHolder.resetForNewRun()
        guard FileManager.default.isExecutableFile(atPath: adbPath) else {
            daemonState = .missingExecutable
            return
        }
        startTrackingLoop()
    }

    func shutdown() {
        isStopping = true
        trackerTask?.cancel()
        trackerTask = nil
        socketHolder.shutdownActive(markCancelled: true)
        if ownsServerProcess, let proc = serverProcess, proc.isRunning {
            proc.terminate()
        }
        serverProcess = nil
    }

    func restartServer() {
        clearAllCertRejections()
        daemonState = .starting
        pendingFallbackAddresses.removeAll()
        needsReconcileAgain = false
        cachedNames.removeAll()
        cachedEndpoints.removeAll()
        inFlightMetadataKeys.removeAll()
        Task.detached { [adbPath] in
            _ = Self.runADBCommand(adbPath: adbPath, args: ["kill-server"], timeout: 10)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let proc = self.serverProcess, proc.isRunning {
                    proc.terminate()
                }
                self.serverProcess = nil
                self.ownsServerProcess = false
                self.socketHolder.shutdownActive(markCancelled: false)
            }
        }
    }

    func reconnectDevices() {
        guard !isReconnecting else { return }
        isReconnecting = true
        let existingFallbacks = pendingFallbackAddresses

        Task.detached { [weak self, adbPath] in
            defer {
                Task { @MainActor [weak self] in
                    self?.isReconnecting = false
                }
            }

            _ = Self.runADBCommand(adbPath: adbPath, args: ["reconnect", "offline"], timeout: 10)

            // Preserve enumeration errors instead of treating failure as "0 devices".
            guard let freshDevices = Self.fetchDevicesSync(adbPath: adbPath) else {
                return
            }
            guard case .success(let allServices) = Self.fetchMDNSServicesSync(adbPath: adbPath) else {
                return
            }
            let services = allServices.filter { $0.serviceType.contains("_adb-tls-connect._tcp") }

            if !existingFallbacks.isEmpty {
                let removed = Self.reconcileDuplicatesSync(
                    adbPath: adbPath,
                    devices: freshDevices,
                    services: services,
                    allowedAddresses: existingFallbacks
                )
                if !removed.isEmpty {
                    await MainActor.run { [weak self] in
                        self?.pendingFallbackAddresses.subtract(removed)
                    }
                }
            }

            let readyMDNSInstances = Set(freshDevices.filter(\.isReady).compactMap(\.mdnsInstanceName))
            let readySerials = Set(freshDevices.filter(\.isReady).map(\.serial))

            var connectedFallbacks: [String] = []
            for svc in services {
                if !readyMDNSInstances.contains(svc.instance) && !readySerials.contains(svc.address) {
                    let res = Self.runADBCommand(adbPath: adbPath, args: ["connect", svc.address], timeout: 10)
                    if !res.timedOut && !res.cancelled && res.exitCode == 0 {
                        connectedFallbacks.append(svc.address)
                    }
                }
            }

            let fallbacks = connectedFallbacks
            if !fallbacks.isEmpty {
                await MainActor.run { [weak self] in
                    self?.pendingFallbackAddresses.formUnion(fallbacks)
                }

                try? await Task.sleep(for: .milliseconds(600))
                if let postDevices = Self.fetchDevicesSync(adbPath: adbPath),
                   case .success(let postServices) = Self.fetchMDNSServicesSync(adbPath: adbPath) {
                    let tlsServices = postServices.filter { $0.serviceType.contains("_adb-tls-connect._tcp") }
                    let removed = Self.reconcileDuplicatesSync(
                        adbPath: adbPath,
                        devices: postDevices,
                        services: tlsServices,
                        allowedAddresses: Set(fallbacks)
                    )
                    if !removed.isEmpty {
                        await MainActor.run { [weak self] in
                            self?.pendingFallbackAddresses.subtract(removed)
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    private nonisolated static func reconcileDuplicatesSync(
        adbPath: String,
        devices: [ADBDevice],
        services: [MDNSService],
        allowedAddresses: Set<String>
    ) -> Set<String> {
        let readyMDNSInstances = Set(devices.filter(\.isReady).compactMap(\.mdnsInstanceName))
        let readySerials = Set(devices.filter(\.isReady).map(\.serial))
        var removed: Set<String> = []
        for svc in services where readyMDNSInstances.contains(svc.instance) {
            guard allowedAddresses.contains(svc.address), readySerials.contains(svc.address) else {
                continue
            }
            let res = runADBCommand(adbPath: adbPath, args: ["disconnect", svc.address], timeout: 5)
            if !res.timedOut && !res.cancelled && res.exitCode == 0 {
                removed.insert(svc.address)
            }
        }
        return removed
    }

    func disconnect(serial: String) {
        guard devices.first(where: { $0.serial == serial })?.canStayDisconnected == true else { return }
        pendingFallbackAddresses.remove(serial)
        Task.detached { [adbPath] in
            _ = Self.runADBCommand(adbPath: adbPath, args: ["disconnect", serial], timeout: 10)
        }
    }

    func fetchMDNSServices() async -> Result<[MDNSService], MDNSQueryError> {
        let path = adbPath
        return await runCancellableADB { box in
            Self.fetchMDNSServicesSync(adbPath: path, processBox: box)
        }
    }

    func pair(address: String, code: String) async -> (Bool, String) {
        let path = adbPath
        let result = await runCancellableADB { box in
            Self.runADBCommand(
                adbPath: path,
                args: ["pair", address],
                stdinData: Data((code + "\n").utf8),
                timeout: 30,
                processBox: box
            )
        }

        if result.timedOut {
            return (false, "Pairing timed out waiting for response from \(address).")
        }
        if result.cancelled {
            return (false, "Pairing cancelled.")
        }

        let cleanedStdout = result.stdout
            .replacingOccurrences(of: "Enter pairing code:", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedStderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined = [cleanedStdout, cleanedStderr]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        let ok = result.exitCode == 0 && combined.localizedCaseInsensitiveContains("successfully paired")
        if ok {
            // Only clear unattributed rejection; per-phone rejections clear individually once
            // each affected phone completes a ready wireless connection.
            unattributedCertRejection = false
            updateCertWarningFlag()
        }
        return (ok, combined.isEmpty ? (ok ? "Successfully paired." : "Pairing failed.") : combined)
    }

    private func runCancellableADB<T: Sendable>(
        _ work: @escaping @Sendable (CancellableProcessBox) -> T
    ) async -> T {
        let box = CancellableProcessBox()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                work(box)
            }.value
        } onCancel: {
            box.cancel()
        }
    }

    // MARK: - Certificate Rejection Tracking

    private func updateCertWarningFlag() {
        certRejectedWarning = !rejectedWirelessSerials.isEmpty || unattributedCertRejection
    }

    private func clearAllCertRejections() {
        rejectedWirelessSerials.removeAll()
        unattributedCertRejection = false
        awaitingRejectionSerial = false
        stderrByteBuffer.removeAll(keepingCapacity: false)
        updateCertWarningFlag()
    }

    private func processServerStderrData(_ data: Data) {
        let maxPartialLineBytes = 8192
        stderrByteBuffer.append(data)

        // Frame on raw LF (0x0A) bytes so partial UTF-8 sequences and CRLF never drop lines.
        while let newlineIdx = stderrByteBuffer.firstIndex(of: 0x0A) {
            var lineBytes = stderrByteBuffer[..<newlineIdx]
            if lineBytes.last == 0x0D {
                lineBytes = lineBytes.dropLast()
            }
            let line = String(decoding: lineBytes, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            stderrByteBuffer.removeSubrange(...newlineIdx)
            guard !line.isEmpty else { continue }

            if line.contains("SSLV3_ALERT_CERTIFICATE_UNKNOWN") {
                awaitingRejectionSerial = true
                unattributedCertRejection = true
                updateCertWarningFlag()
            } else if awaitingRejectionSerial, let serial = Self.extractTLSSerial(from: line) {
                rejectedWirelessSerials.insert(serial)
                unattributedCertRejection = false
                awaitingRejectionSerial = false
                updateCertWarningFlag()
            }
        }

        // Cap retained incomplete line at 8,192 bytes.
        if stderrByteBuffer.count > maxPartialLineBytes {
            stderrByteBuffer.removeAll(keepingCapacity: false)
        }
    }

    private nonisolated static func extractTLSSerial(from logLine: String) -> String? {
        for token in logLine.split(whereSeparator: \.isWhitespace) {
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ":,"))
            if trimmed.contains("._adb-tls-connect._tcp") {
                return trimmed
            }
        }
        return nil
    }

    // MARK: - Device Metadata Resolution & Fallback Reconciliation

    private func metadataKey(for device: ADBDevice) -> String {
        "\(device.serial)#\(device.transportId ?? "")"
    }

    private func applyDeviceSnapshot(_ rawDevices: [ADBDevice]) {
        let activeKeys = Set(rawDevices.map(metadataKey(for:)))
        cachedNames = cachedNames.filter { activeKeys.contains($0.key) }
        cachedEndpoints = cachedEndpoints.filter { activeKeys.contains($0.key) }

        var enriched: [ADBDevice] = []
        for var dev in rawDevices {
            let key = metadataKey(for: dev)
            dev.friendlyName = cachedNames[key]
            if let ep = cachedEndpoints[key] {
                dev.resolvedEndpoint = ep
            } else if ADBDevice.looksLikeHostPort(dev.serial) {
                dev.resolvedEndpoint = dev.serial
            }
            enriched.append(dev)
        }

        self.devices = enriched

        // Clear certificate rejection only for wireless serials that actually connected cleanly.
        let readyWirelessSerials = Set(enriched.filter { $0.isReady && $0.isWireless }.map(\.serial))
        if !readyWirelessSerials.isEmpty {
            rejectedWirelessSerials.subtract(readyWirelessSerials)
            if rejectedWirelessSerials.isEmpty && unattributedCertRejection && !awaitingRejectionSerial {
                // Only clear an unattributed rejection once a wireless TLS connection succeeds.
                if enriched.contains(where: { $0.isReady && $0.mdnsInstanceName != nil }) {
                    unattributedCertRejection = false
                }
            }
            updateCertWarningFlag()
        }

        // Prune pending fallback addresses that are no longer connected.
        let currentSerials = Set(enriched.map(\.serial))
        pendingFallbackAddresses = pendingFallbackAddresses.intersection(currentSerials)

        // If any fallback direct ip:port transport coexists with a ready mDNS transport,
        // reconcile asynchronously; coalesce updates arriving mid-check so none are missed.
        if !pendingFallbackAddresses.isEmpty &&
           enriched.contains(where: { $0.isReady && $0.mdnsInstanceName != nil }) {
            if reconcilingDuplicates {
                needsReconcileAgain = true
            } else {
                triggerPendingDuplicateReconciliation()
            }
        }

        for dev in enriched where dev.isReady {
            let key = metadataKey(for: dev)
            let needsName = cachedNames[key] == nil
            let needsEndpoint = dev.isWireless && dev.resolvedEndpoint == nil
            if (needsName || needsEndpoint) && !inFlightMetadataKeys.contains(key) {
                inFlightMetadataKeys.insert(key)
                resolveMetadata(for: dev, cacheKey: key)
            }
        }
    }

    private func triggerPendingDuplicateReconciliation() {
        guard !pendingFallbackAddresses.isEmpty,
              devices.contains(where: { $0.isReady && $0.mdnsInstanceName != nil }) else {
            return
        }
        reconcilingDuplicates = true
        needsReconcileAgain = false
        let snapshotCopy = devices
        let allowed = pendingFallbackAddresses
        let path = adbPath

        Task.detached(priority: .utility) { [weak self] in
            var removed: Set<String> = []
            if case .success(let services) = Self.fetchMDNSServicesSync(adbPath: path) {
                let tlsServices = services.filter { $0.serviceType.contains("_adb-tls-connect._tcp") }
                removed = Self.reconcileDuplicatesSync(
                    adbPath: path,
                    devices: snapshotCopy,
                    services: tlsServices,
                    allowedAddresses: allowed
                )
            }
            let confirmedRemoved = removed
            await MainActor.run { [weak self] in
                guard let self else { return }
                if !confirmedRemoved.isEmpty {
                    self.pendingFallbackAddresses.subtract(confirmedRemoved)
                }
                self.reconcilingDuplicates = false
                if self.needsReconcileAgain {
                    self.needsReconcileAgain = false
                    self.triggerPendingDuplicateReconciliation()
                }
            }
        }
    }

    private func resolveMetadata(for device: ADBDevice, cacheKey: String) {
        let path = adbPath
        Task.detached(priority: .utility) { [weak self] in
            let friendly = Self.queryFriendlyNameSync(adbPath: path, device: device)
            let endpoint = Self.resolveEndpointSync(adbPath: path, device: device)

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlightMetadataKeys.remove(cacheKey)
                guard let idx = self.devices.firstIndex(where: { self.metadataKey(for: $0) == cacheKey }) else {
                    return
                }
                if let friendly, !friendly.isEmpty {
                    self.cachedNames[cacheKey] = friendly
                    self.devices[idx].friendlyName = friendly
                }
                if let endpoint, !endpoint.isEmpty {
                    self.cachedEndpoints[cacheKey] = endpoint
                    self.devices[idx].resolvedEndpoint = endpoint
                }
            }
        }
    }

    private nonisolated static func queryFriendlyNameSync(adbPath: String, device: ADBDevice) -> String? {
        let selectorArgs: [String]
        if let tid = device.transportId, !tid.isEmpty {
            selectorArgs = ["-t", tid]
        } else {
            selectorArgs = ["-s", device.serial]
        }

        let cmd = selectorArgs + [
            "shell",
            "echo \"M:$(getprop ro.product.marketname)\"; echo \"O:$(getprop ro.vendor.oplus.market.name)\"; echo \"B:$(getprop ro.product.manufacturer)\"; echo \"D:$(getprop ro.product.model)\""
        ]
        let res = runADBCommand(adbPath: adbPath, args: cmd, timeout: 5)
        guard res.exitCode == 0 else { return nil }

        var marketName = ""
        var oplusMarketName = ""
        var manufacturer = ""
        var propModel = ""

        for rawLine in res.stdout.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("M:") {
                marketName = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("O:") {
                oplusMarketName = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("B:") {
                manufacturer = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("D:") {
                propModel = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
        }

        if !marketName.isEmpty { return marketName }
        if !oplusMarketName.isEmpty { return oplusMarketName }

        let model = !propModel.isEmpty
            ? propModel
            : (device.model?.replacingOccurrences(of: "_", with: " ") ?? "")

        if !manufacturer.isEmpty && !model.isEmpty {
            if model.lowercased().hasPrefix(manufacturer.lowercased()) {
                return model
            }
            let prettyMfr = manufacturer == manufacturer.lowercased()
                ? manufacturer.prefix(1).uppercased() + manufacturer.dropFirst()
                : manufacturer
            return "\(prettyMfr) \(model)"
        }
        if !model.isEmpty { return model }
        return nil
    }

    private nonisolated static func resolveEndpointSync(adbPath: String, device: ADBDevice) -> String? {
        if ADBDevice.looksLikeHostPort(device.serial) {
            return device.serial
        }
        guard let instance = device.mdnsInstanceName else { return nil }
        guard case .success(let services) = fetchMDNSServicesSync(adbPath: adbPath) else { return nil }
        if let match = services.first(where: {
            $0.instance == instance && $0.serviceType.contains("_adb-tls-connect._tcp")
        }) {
            return match.address
        }
        return nil
    }

    // MARK: - Server Supervision

    private func ensureServerRunning() {
        guard !isStopping else { return }
        if let proc = serverProcess, proc.isRunning {
            return
        }
        if Self.canConnectToServerPort() {
            ownsServerProcess = false
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: adbPath)
        proc.arguments = ["-L", Self.serverSocketArg, "server", "nodaemon"]
        proc.environment = Self.sanitizedADBEnvironment()

        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            // DispatchQueue.main is strictly FIFO, preserving exact chunk order for line framing.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.processServerStderrData(data)
                }
            }
        }

        proc.terminationHandler = { [weak self] _ in
            errPipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.serverProcess === proc {
                    self.serverProcess = nil
                }
            }
        }

        do {
            try proc.run()
            self.serverProcess = proc
            self.stderrPipe = errPipe
            self.ownsServerProcess = true
        } catch {
            self.daemonState = .error("Failed to launch ADB")
        }
    }

    // MARK: - Event-driven host:track-devices-l stream

    private func startTrackingLoop() {
        trackerTask?.cancel()
        trackerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.isStopping { return }

                self.ensureServerRunning()

                let reachable = await Task.detached { () -> Bool in
                    for _ in 0..<15 {
                        if Self.canConnectToServerPort() { return true }
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                    return false
                }.value

                if !reachable {
                    self.daemonState = .starting
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }

                await self.streamTrackDevices()

                if self.isStopping || Task.isCancelled { return }
                self.devices = []
                self.daemonState = .starting
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private func streamTrackDevices() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer { continuation.resume() }
                guard let self else { return }

                let fd = Self.openADBServerSocket()
                guard fd >= 0 else { return }

                // Worker has sole ownership of closing `fd`.
                guard self.socketHolder.register(fd) else {
                    Darwin.close(fd)
                    return
                }
                defer {
                    self.socketHolder.unregister(expected: fd)
                    Darwin.close(fd)
                }

                // Bounded timeout for the initial protocol handshake and first snapshot.
                Self.setSocketTimeout(fd: fd, seconds: 5)

                let command = "host:track-devices-l"
                let packet = String(format: "%04x%@", command.utf8.count, command)
                guard Self.writeAll(fd: fd, string: packet) else { return }

                guard let status = Self.readExactString(fd: fd, count: 4), status == "OKAY" else {
                    return
                }

                var receivedInitialSnapshot = false

                while true {
                    guard let lenHex = Self.readExactString(fd: fd, count: 4),
                          let payloadLen = Self.parseStrictHexLength(lenHex) else {
                        break
                    }

                    let payload: String
                    if payloadLen == 0 {
                        payload = ""
                    } else {
                        guard let text = Self.readExactString(fd: fd, count: payloadLen) else {
                            break
                        }
                        payload = text
                    }

                    if !receivedInitialSnapshot {
                        receivedInitialSnapshot = true
                        Self.setSocketTimeout(fd: fd, seconds: 0)
                    }

                    let parsed = Self.parseTrackDevicesPayload(payload)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if self.daemonState != .running {
                            self.daemonState = .running
                        }
                        self.applyDeviceSnapshot(parsed)
                    }
                }
            }
        }
    }

    // MARK: - Low-level socket & process helpers

    private nonisolated static func sanitizedADBEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = NSHomeDirectory()
        env["ADB_MDNS_AUTO_CONNECT"] = "adb-tls-connect"
        env.removeValue(forKey: "ADB_SERVER_SOCKET")
        env.removeValue(forKey: "ANDROID_ADB_SERVER_ADDRESS")
        env.removeValue(forKey: "ANDROID_ADB_SERVER_PORT")
        return env
    }

    private nonisolated static func openADBServerSocket() -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = serverPort.bigEndian
        addr.sin_addr.s_addr = inet_addr(serverHost)

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res != 0 {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    private nonisolated static func setSocketTimeout(fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &tv,
            socklen_t(MemoryLayout<timeval>.size)
        )
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &tv,
            socklen_t(MemoryLayout<timeval>.size)
        )
    }

    private nonisolated static func canConnectToServerPort() -> Bool {
        let fd = openADBServerSocket()
        if fd >= 0 {
            Darwin.close(fd)
            return true
        }
        return false
    }

    private nonisolated static func parseStrictHexLength(_ hex: String) -> Int? {
        let bytes = Array(hex.utf8)
        guard bytes.count == 4 else { return nil }
        var value = 0
        for b in bytes {
            let nibble: Int
            switch b {
            case 48...57: nibble = Int(b - 48)       // '0'...'9'
            case 65...70: nibble = Int(b - 65) + 10  // 'A'...'F'
            case 97...102: nibble = Int(b - 97) + 10 // 'a'...'f'
            default: return nil
            }
            value = (value << 4) | nibble
        }
        return value
    }

    private nonisolated static func writeAll(fd: Int32, string: String) -> Bool {
        let bytes = Array(string.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { ptr in
                Darwin.send(fd, ptr.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
            }
            if written <= 0 { return false }
            offset += written
        }
        return true
    }

    private nonisolated static func writePipeSafely(handle: FileHandle, data: Data) {
        let fd = handle.fileDescriptor
        if fd >= 0 {
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                while offset < data.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                    if n > 0 {
                        offset += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        // EPIPE or other write failure: child closed stdin early; exit cleanly.
                        break
                    }
                }
            }
        }
        try? handle.close()
    }

    private nonisolated static func readExactString(fd: Int32, count: Int) -> String? {
        guard count >= 0 else { return nil }
        if count == 0 { return "" }
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = buffer.withUnsafeMutableBytes { ptr in
                Darwin.recv(fd, ptr.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if n <= 0 { return nil }
            offset += n
        }
        return String(bytes: buffer, encoding: .utf8)
    }

    private nonisolated static func parseTrackDevicesPayload(_ payload: String) -> [ADBDevice] {
        var result: [ADBDevice] = []
        for rawLine in payload.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard tokens.count >= 2 else { continue }
            let serial = tokens[0]
            let state = tokens[1]

            var model: String?
            var product: String?
            var deviceCode: String?
            var transportId: String?

            for token in tokens.dropFirst(2) {
                if let colonIdx = token.firstIndex(of: ":") {
                    let key = String(token[..<colonIdx])
                    let value = String(token[token.index(after: colonIdx)...])
                    switch key {
                    case "model": model = value
                    case "product": product = value
                    case "device": deviceCode = value
                    case "transport_id": transportId = value
                    default: break
                    }
                }
            }

            result.append(ADBDevice(
                serial: serial,
                state: state,
                model: model,
                product: product,
                deviceCode: deviceCode,
                transportId: transportId
            ))
        }
        return result
    }

    /// Returns `nil` when enumeration fails (nonzero exit / timeout / cancelled) so callers
    /// never mistake a command failure for "0 devices connected".
    private nonisolated static func fetchDevicesSync(adbPath: String) -> [ADBDevice]? {
        let res = runADBCommand(adbPath: adbPath, args: ["devices", "-l"], timeout: 5)
        guard !res.timedOut, !res.cancelled, res.exitCode == 0 else { return nil }
        let lines = res.stdout.split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("List of devices") }
            .joined(separator: "\n")
        return parseTrackDevicesPayload(lines)
    }

    private nonisolated static func fetchMDNSServicesSync(
        adbPath: String,
        processBox: CancellableProcessBox? = nil
    ) -> Result<[MDNSService], MDNSQueryError> {
        let res = runADBCommand(
            adbPath: adbPath,
            args: ["mdns", "services"],
            timeout: 5,
            processBox: processBox
        )
        if res.cancelled {
            return .failure(MDNSQueryError(message: "Cancelled"))
        }
        if res.timedOut {
            return .failure(MDNSQueryError(message: "adb mdns services timed out."))
        }
        guard res.exitCode == 0 else {
            let msg = [res.stderr, res.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? "adb mdns services exited with status \(res.exitCode)."
            return .failure(MDNSQueryError(message: msg))
        }

        var services: [MDNSService] = []
        for rawLine in res.stdout.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("List of") { continue }
            let cols = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard cols.count >= 3 else { continue }
            services.append(MDNSService(
                instance: cols[0],
                serviceType: cols[1],
                address: cols[cols.count - 1]
            ))
        }
        return .success(services)
    }

    private struct CommandResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let timedOut: Bool
        let cancelled: Bool
    }

    private nonisolated static func runADBCommand(
        adbPath: String,
        args: [String],
        stdinData: Data? = nil,
        timeout: TimeInterval = 10,
        processBox: CancellableProcessBox? = nil
    ) -> CommandResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: adbPath)
        proc.arguments = ["-L", serverSocketArg] + args
        proc.environment = sanitizedADBEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let inPipe: Pipe?
        if stdinData != nil {
            let pipe = Pipe()
            proc.standardInput = pipe
            inPipe = pipe
        } else {
            proc.standardInput = FileHandle.nullDevice
            inPipe = nil
        }

        if let processBox, !processBox.attach(proc) {
            return CommandResult(exitCode: -1, stdout: "", stderr: "", timedOut: false, cancelled: true)
        }
        defer { processBox?.detach() }

        let overallDeadline = DispatchTime.now() + timeout

        do {
            try proc.run()
        } catch {
            return CommandResult(exitCode: -1, stdout: "", stderr: error.localizedDescription, timedOut: false, cancelled: false)
        }

        // Close the attach -> run() cancellation race immediately after launch.
        processBox?.terminateIfCancelled()

        let ioQueue = DispatchQueue.global(qos: .utility)
        let outReader = NonBlockingPipeReader(handle: outPipe.fileHandleForReading, queue: ioQueue)
        let errReader = NonBlockingPipeReader(handle: errPipe.fileHandleForReading, queue: ioQueue)

        if let inPipe, let stdinData {
            DispatchQueue.global(qos: .userInitiated).async {
                writePipeSafely(handle: inPipe.fileHandleForWriting, data: stdinData)
            }
        }

        final class TimeoutFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func mark() { lock.lock(); value = true; lock.unlock() }
            var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let timedOutFlag = TimeoutFlag()

        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        timer.schedule(deadline: overallDeadline)
        timer.setEventHandler {
            if proc.isRunning {
                timedOutFlag.mark()
                proc.terminate()
                ioQueue.asyncAfter(deadline: .now() + 0.5) {
                    if proc.isRunning {
                        kill(proc.processIdentifier, SIGKILL)
                    }
                }
            }
        }
        timer.resume()

        proc.waitUntilExit()
        timer.cancel()

        // Bound pipe EOF collection to the remaining deadline (at most 500ms past child exit)
        // so a descendant process holding stdout/stderr open can never stall the worker forever.
        let postExitDeadline = min(overallDeadline, DispatchTime.now() + .milliseconds(500))
        let outData = outReader.finish(deadline: postExitDeadline)
        let errData = errReader.finish(deadline: postExitDeadline)

        let wasTimedOut = timedOutFlag.isSet
        let wasCancelled = !wasTimedOut && (processBox?.isCancelled == true)
        return CommandResult(
            exitCode: proc.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? "",
            timedOut: wasTimedOut,
            cancelled: wasCancelled
        )
    }
}
