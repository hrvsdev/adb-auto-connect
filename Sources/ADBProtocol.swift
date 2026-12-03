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

enum DaemonState: Equatable, Sendable {
    case starting
    case running
    case missingExecutable
    case error(String)
}

private final class SocketHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1

    func set(_ newFD: Int32) {
        lock.lock()
        fd = newFD
        lock.unlock()
    }

    func clear(expected expectedFD: Int32) {
        lock.lock()
        if fd == expectedFD {
            fd = -1
        }
        lock.unlock()
    }

    func closeActive() {
        lock.lock()
        let current = fd
        fd = -1
        lock.unlock()
        if current >= 0 {
            Darwin.shutdown(current, SHUT_RDWR)
            Darwin.close(current)
        }
    }
}

@MainActor
final class ADBManager: ObservableObject {
    @Published var devices: [ADBDevice] = []
    @Published var daemonState: DaemonState = .starting
    @Published var certRejectedWarning: Bool = false

    let adbPath: String
    private var serverProcess: Process?
    private var stderrPipe: Pipe?
    private var trackerTask: Task<Void, Never>?
    private var isStopping = false
    private var ownsServerProcess = false
    private let socketHolder = SocketHolder()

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
        socketHolder.closeActive()
        if ownsServerProcess, let proc = serverProcess, proc.isRunning {
            proc.terminate()
        }
        serverProcess = nil
    }

    func restartServer() {
        certRejectedWarning = false
        daemonState = .starting
        cachedNames.removeAll()
        cachedEndpoints.removeAll()
        inFlightMetadataKeys.removeAll()
        Task.detached { [adbPath] in
            _ = Self.runADBCommand(adbPath: adbPath, args: ["kill-server"])
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let proc = self.serverProcess, proc.isRunning {
                    proc.terminate()
                }
                self.serverProcess = nil
                self.ownsServerProcess = false
                self.socketHolder.closeActive()
            }
        }
    }

    func reconnectDevices() {
        let currentDevices = self.devices
        Task.detached { [adbPath] in
            _ = Self.runADBCommand(adbPath: adbPath, args: ["reconnect", "offline"])
            let services = Self.fetchMDNSServicesSync(adbPath: adbPath)
                .filter { $0.serviceType.contains("_adb-tls-connect._tcp") }

            let readyMDNSInstances = Set(
                currentDevices
                    .filter(\.isReady)
                    .compactMap(\.mdnsInstanceName)
            )
            let readySerials = Set(
                currentDevices
                    .filter(\.isReady)
                    .map(\.serial)
            )

            // If both an mDNS transport and a direct ip:port transport exist for the same service,
            // drop the redundant ip:port duplicate so adb commands don't hit "more than one device".
            for svc in services where readyMDNSInstances.contains(svc.instance) {
                if readySerials.contains(svc.address) {
                    _ = Self.runADBCommand(adbPath: adbPath, args: ["disconnect", svc.address])
                }
            }

            // Only fall back to direct ip:port connect when the device is not already connected via mDNS or IP.
            for svc in services {
                if !readyMDNSInstances.contains(svc.instance) && !readySerials.contains(svc.address) {
                    _ = Self.runADBCommand(adbPath: adbPath, args: ["connect", svc.address])
                }
            }
        }
    }

    func disconnect(serial: String) {
        guard devices.first(where: { $0.serial == serial })?.isWireless == true else { return }
        Task.detached { [adbPath] in
            _ = Self.runADBCommand(adbPath: adbPath, args: ["disconnect", serial])
        }
    }

    func fetchMDNSServices() async -> [MDNSService] {
        let path = adbPath
        return await Task.detached {
            Self.fetchMDNSServicesSync(adbPath: path)
        }.value
    }

    func pair(address: String, code: String) async -> (Bool, String) {
        let path = adbPath
        let result = await Task.detached {
            Self.runADBCommand(adbPath: path, args: ["pair", address, code])
        }.value
        let combined = [result.stdout, result.stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let ok = result.exitCode == 0 && combined.localizedCaseInsensitiveContains("successfully paired")
        if ok {
            certRejectedWarning = false
        }
        return (ok, combined.isEmpty ? (ok ? "Successfully paired." : "Pairing failed.") : combined)
    }

    // MARK: - Device Metadata Resolution (off menu tracking)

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
        if enriched.contains(where: \.isReady) {
            self.certRejectedWarning = false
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
        var selectorArgs: [String]
        if let tid = device.transportId, !tid.isEmpty {
            selectorArgs = ["-t", tid]
        } else {
            selectorArgs = ["-s", device.serial]
        }

        let cmd = selectorArgs + [
            "shell",
            "echo \"M:$(getprop ro.product.marketname)\"; echo \"O:$(getprop ro.vendor.oplus.market.name)\"; echo \"B:$(getprop ro.product.manufacturer)\"; echo \"D:$(getprop ro.product.model)\""
        ]
        let res = runADBCommand(adbPath: adbPath, args: cmd)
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
        let services = fetchMDNSServicesSync(adbPath: adbPath)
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
        if Self.canConnectToPort5037() {
            ownsServerProcess = false
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: adbPath)
        proc.arguments = ["server", "nodaemon"]

        var env = ProcessInfo.processInfo.environment
        env["HOME"] = NSHomeDirectory()
        env["ADB_MDNS_AUTO_CONNECT"] = "adb-tls-connect"
        proc.environment = env

        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            if text.contains("SSLV3_ALERT_CERTIFICATE_UNKNOWN") {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.connectedCount == 0 {
                        self.certRejectedWarning = true
                    }
                }
            } else if text.contains("Handshake succeeded") {
                Task { @MainActor [weak self] in
                    self?.certRejectedWarning = false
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

                let connected = await Task.detached { () -> Bool in
                    for _ in 0..<15 {
                        if Self.canConnectToPort5037() { return true }
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                    return false
                }.value

                if !connected {
                    self.daemonState = .starting
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }

                self.daemonState = .running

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

                self.socketHolder.set(fd)
                defer {
                    self.socketHolder.clear(expected: fd)
                    Darwin.close(fd)
                }

                let command = "host:track-devices-l"
                let packet = String(format: "%04x%@", command.utf8.count, command)
                guard Self.writeAll(fd: fd, string: packet) else { return }

                guard let status = Self.readExactString(fd: fd, count: 4), status == "OKAY" else {
                    return
                }

                while true {
                    guard let lenHex = Self.readExactString(fd: fd, count: 4),
                          let payloadLen = Int(lenHex, radix: 16) else {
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

                    let parsed = Self.parseTrackDevicesPayload(payload)
                    Task { @MainActor [weak self] in
                        self?.applyDeviceSnapshot(parsed)
                    }
                }
            }
        }
    }

    // MARK: - Low-level helpers

    private nonisolated static func openADBServerSocket() -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(5037).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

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

    private nonisolated static func canConnectToPort5037() -> Bool {
        let fd = openADBServerSocket()
        if fd >= 0 {
            Darwin.close(fd)
            return true
        }
        return false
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

    private nonisolated static func readExactString(fd: Int32, count: Int) -> String? {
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

    private nonisolated static func fetchMDNSServicesSync(adbPath: String) -> [MDNSService] {
        let res = runADBCommand(adbPath: adbPath, args: ["mdns", "services"])
        guard res.exitCode == 0 else { return [] }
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
        return services
    }

    private nonisolated static func runADBCommand(adbPath: String, args: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: adbPath)
        proc.arguments = args

        var env = ProcessInfo.processInfo.environment
        env["HOME"] = NSHomeDirectory()
        env["ADB_MDNS_AUTO_CONNECT"] = "adb-tls-connect"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return (
            proc.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
